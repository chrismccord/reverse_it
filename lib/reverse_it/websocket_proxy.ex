defmodule ReverseIt.WebSocketProxy do
  @moduledoc """
  WebSocket proxy handler implementing the WebSock behavior.
  Maintains bidirectional connection between client and backend.
  """

  require Logger
  alias ReverseIt.{Config, Headers, Upstream}

  @behaviour WebSock

  @frame_token_scale 1_000
  @max_wire_frame_header_bytes 14

  defstruct [
    :config,
    :conn,
    :websocket,
    :request_ref,
    :client,
    :backend_upgrade_timer,
    initial_backend_data: <<>>,
    pending_frames: [],
    pending_bytes: 0,
    backend_frame_tokens: nil,
    backend_frame_tokens_at: nil,
    client_frame_tokens: nil,
    client_frame_tokens_at: nil
  ]

  @type t :: %__MODULE__{
          config: Config.t(),
          conn: Mint.HTTP.t(),
          websocket: Mint.WebSocket.t(),
          request_ref: Mint.Types.request_ref(),
          client: map(),
          backend_upgrade_timer: reference() | nil,
          initial_backend_data: binary(),
          pending_frames: [Mint.WebSocket.frame()],
          pending_bytes: non_neg_integer(),
          backend_frame_tokens: non_neg_integer() | nil,
          backend_frame_tokens_at: integer() | nil,
          client_frame_tokens: non_neg_integer() | nil,
          client_frame_tokens_at: integer() | nil
        }

  @doc """
  Initializes the WebSocket proxy connection.

  The state contains:
  - config: Backend configuration
  - client_headers: Original client headers for forwarding
  """
  @impl WebSock
  def init(%__MODULE__{initial_backend_data: <<>>} = state), do: {:ok, state}

  def init(%__MODULE__{} = state) do
    responses = [{:data, state.request_ref, state.initial_backend_data}]
    process_backend_responses(responses, %{state | initial_backend_data: <<>>})
  end

  def init(opts) do
    config = Keyword.fetch!(opts, :config)
    client = Keyword.fetch!(opts, :client)

    # Connect to backend
    case Upstream.connect(config) do
      {:ok, conn} ->
        # Build target path
        target_path = Config.build_target_path(config, Keyword.get(opts, :path, "/"))

        # Add query string if present
        target_path =
          case Keyword.get(opts, :query_string) do
            nil -> target_path
            "" -> target_path
            qs -> target_path <> "?" <> qs
          end

        # Prepare headers for WebSocket upgrade
        headers = Headers.websocket_request_headers(client, config)

        # Upgrade to WebSocket
        case Mint.WebSocket.upgrade(Config.websocket_scheme(config), conn, target_path, headers) do
          {:ok, conn, request_ref} ->
            timer =
              Process.send_after(
                self(),
                :reverse_it_backend_websocket_upgrade_timeout,
                config.websocket_backend_upgrade_timeout
              )

            # Return immediately with partial state
            # The upgrade response will be handled in handle_info/2
            state = %__MODULE__{
              config: config,
              conn: conn,
              websocket: nil,
              request_ref: request_ref,
              client: client,
              backend_upgrade_timer: timer
            }

            Logger.debug("WebSocket upgrade initiated, waiting for backend response")
            {:ok, state}

          {:error, reason} ->
            Logger.error("Failed to initiate WebSocket upgrade: #{inspect(reason)}")
            {:stop, :normal, %__MODULE__{config: config, conn: conn}}
        end

      {:error, reason} ->
        Logger.error("Failed to connect to backend: #{inspect(reason)}")
        {:stop, :normal, %__MODULE__{config: config}}
    end
  end

  @doc """
  Handles incoming frames from the client and forwards them to the backend.
  """
  @impl WebSock
  def handle_in({data, opcode: opcode}, state) do
    frame =
      case opcode do
        :text -> {:text, data}
        :binary -> {:binary, data}
        :ping -> {:ping, data}
        :pong -> {:pong, data}
      end

    if byte_size(data) > state.config.max_websocket_frame_size do
      {:stop, :message_too_large, {1009, "message too large"}, state}
    else
      case consume_client_frame(state) do
        {:ok, state} ->
          if state.websocket == nil do
            buffer_pending_frame(frame, data, state)
          else
            send_frame_to_backend(frame, state)
          end

        :limit_exceeded ->
          {:stop, :frame_rate_limit, {1008, "frame rate limit exceeded"}, state}
      end
    end
  end

  @doc """
  Handles control frames from the client.
  """
  @impl WebSock
  def handle_control({data, opcode: opcode}, state) when opcode in [:ping, :pong] do
    case consume_client_frame(state) do
      {:ok, state} ->
        if state.websocket == nil do
          {:ok, state}
        else
          case Mint.WebSocket.encode(state.websocket, {opcode, data}) do
            {:ok, websocket, encoded_data} ->
              case Mint.WebSocket.stream_request_body(state.conn, state.request_ref, encoded_data) do
                {:ok, conn} ->
                  {:ok, %{state | conn: conn, websocket: websocket}}

                {:error, conn, reason} ->
                  Logger.error("Failed to send #{opcode} to backend: #{inspect(reason)}")
                  {:stop, :normal, %{state | conn: conn}}
              end

            {:error, websocket, reason} ->
              Logger.error("Failed to encode #{opcode}: #{inspect(reason)}")
              {:stop, :normal, %{state | websocket: websocket}}
          end
        end

      :limit_exceeded ->
        {:stop, :frame_rate_limit, {1008, "frame rate limit exceeded"}, state}
    end
  end

  def handle_control({_data, opcode: :close}, state) do
    # Client wants to close, forward to backend if ready
    if state.websocket == nil do
      {:stop, :normal, state}
    else
      case Mint.WebSocket.encode(state.websocket, :close) do
        {:ok, websocket, data} ->
          Mint.WebSocket.stream_request_body(state.conn, state.request_ref, data)
          {:stop, :normal, %{state | websocket: websocket}}

        {:error, _websocket, _reason} ->
          {:stop, :normal, state}
      end
    end
  end

  @doc """
  Handles messages from the backend connection.
  """
  @impl WebSock
  def handle_info(:reverse_it_backend_websocket_upgrade_timeout, %{websocket: nil} = state) do
    Logger.error("Backend WebSocket upgrade timed out")
    {:stop, :backend_upgrade_timeout, {1011, "backend upgrade timeout"}, state}
  end

  def handle_info(:reverse_it_backend_websocket_upgrade_timeout, state) do
    {:ok, state}
  end

  def handle_info(message, state) do
    case Mint.WebSocket.stream(state.conn, message) do
      {:ok, conn, responses} ->
        state = %{state | conn: conn}

        # If websocket is nil, we're still waiting for upgrade
        if state.websocket == nil do
          process_upgrade_responses(responses, state)
        else
          process_backend_responses(responses, state)
        end

      {:error, conn, reason, _responses} ->
        Logger.error("Error streaming from backend: #{inspect(reason)}")
        {:stop, :normal, %{state | conn: conn}}

      :unknown ->
        # Not a Mint message
        {:ok, state}
    end
  end

  @doc """
  Cleanup when connection terminates.
  """
  @impl WebSock
  def terminate(reason, state) do
    Logger.debug("WebSocket proxy terminating: #{inspect(reason)}")

    if state.conn do
      Mint.HTTP.close(state.conn)
    end

    :ok
  end

  # Private functions

  defp process_upgrade_responses(responses, state) do
    # Collect status and headers from responses
    process_upgrade_responses(responses, state, nil, nil)
  end

  defp process_upgrade_responses([], state, status, headers)
       when status != nil and headers != nil do
    # All responses collected, create WebSocket
    Logger.debug("Creating WebSocket with status=#{status}")

    case Mint.WebSocket.new(state.conn, state.request_ref, status, headers) do
      {:ok, conn, websocket} ->
        Logger.debug("WebSocket connection established to backend")
        cancel_backend_upgrade_timer(state)
        state = %{state | conn: conn, websocket: websocket, backend_upgrade_timer: nil}
        # Flush any pending frames that arrived before upgrade completed
        flush_pending_frames(state)

      {:error, conn, reason} ->
        Logger.error("Failed to create WebSocket: #{inspect(reason)}")
        {:stop, :normal, %{state | conn: conn}}
    end
  end

  defp process_upgrade_responses([], state, _status, _headers) do
    # Didn't get complete upgrade response yet, wait for more messages
    {:ok, state}
  end

  defp process_upgrade_responses([response | rest], state, status, headers) do
    case response do
      {:status, ref, new_status} when ref == state.request_ref ->
        if new_status == 101 do
          Logger.debug("WebSocket upgrade successful (101)")
          process_upgrade_responses(rest, state, new_status, headers)
        else
          Logger.error("WebSocket upgrade failed with status: #{new_status}")
          {:stop, :normal, state}
        end

      {:headers, ref, new_headers} when ref == state.request_ref ->
        Logger.debug("Received upgrade headers")
        process_upgrade_responses(rest, state, status, new_headers)

      {:done, ref} when ref == state.request_ref ->
        Logger.debug("Received :done for upgrade")
        # Continue processing with current status/headers
        process_upgrade_responses(rest, state, status, headers)

      {:error, ref, reason} when ref == state.request_ref ->
        Logger.error("WebSocket upgrade error: #{inspect(reason)}")
        {:stop, :normal, state}

      other ->
        Logger.debug("Ignoring upgrade response: #{inspect(other)}")
        process_upgrade_responses(rest, state, status, headers)
    end
  end

  defp process_backend_responses(responses, state) do
    process_backend_responses(responses, state, [])
  end

  defp process_backend_responses([], state, []), do: {:ok, state}

  defp process_backend_responses([], state, acc_frames) do
    {:push, Enum.reverse(acc_frames), state}
  end

  defp process_backend_responses([response | rest], state, acc_frames) do
    case response do
      {:data, ref, data} when ref == state.request_ref ->
        case consume_backend_frames(state, data) do
          {:ok, tokens, updated_at} ->
            case Mint.WebSocket.decode(state.websocket, data) do
              {:ok, websocket, frames} ->
                state = %{
                  state
                  | websocket: websocket,
                    backend_frame_tokens: tokens,
                    backend_frame_tokens_at: updated_at
                }

                if backend_websocket_size_ok?(frames, websocket, state.config) do
                  collect_frames_for_client(frames, rest, state, acc_frames)
                else
                  {:stop, :backend_message_too_large, {1009, "message too large"}, state}
                end

              {:error, websocket, reason} ->
                Logger.error("Failed to decode backend frame: #{inspect(reason)}")
                stop_normal(%{state | websocket: websocket}, acc_frames)
            end

          :limit_exceeded ->
            {:stop, :backend_frame_rate_limit, {1008, "frame rate limit exceeded"}, state}
        end

      {:error, ref, reason} when ref == state.request_ref ->
        Logger.error("Backend connection error: #{inspect(reason)}")
        stop_normal(state, acc_frames)

      {:done, ref} when ref == state.request_ref ->
        # Backend closed connection
        stop_normal(state, acc_frames)

      _other ->
        process_backend_responses(rest, state, acc_frames)
    end
  end

  defp collect_frames_for_client([], remaining_responses, state, acc_frames) do
    process_backend_responses(remaining_responses, state, acc_frames)
  end

  defp collect_frames_for_client(
         [{opcode, _data} = frame | rest],
         remaining_responses,
         state,
         acc_frames
       )
       when opcode in [:text, :binary, :ping, :pong] do
    collect_frames_for_client(rest, remaining_responses, state, [frame | acc_frames])
  end

  defp collect_frames_for_client(
         [{:close, code, reason} | _rest],
         _remaining_responses,
         state,
         []
       ) do
    {:stop, :normal, {code, reason}, state}
  end

  defp collect_frames_for_client(
         [{:close, code, reason} | _rest],
         _remaining_responses,
         state,
         acc_frames
       ) do
    {:stop, :normal, {code, reason}, Enum.reverse(acc_frames), state}
  end

  defp collect_frames_for_client([:close | _rest], _remaining_responses, state, []) do
    {:stop, :normal, 1000, state}
  end

  defp collect_frames_for_client([:close | _rest], _remaining_responses, state, acc_frames) do
    {:stop, :normal, 1000, Enum.reverse(acc_frames), state}
  end

  defp stop_normal(state, []), do: {:stop, :normal, state}
  defp stop_normal(state, acc_frames), do: {:stop, :normal, 1000, Enum.reverse(acc_frames), state}

  defp consume_backend_frames(
         %{
           config: %{
             max_websocket_frames_per_second: :infinity,
             max_websocket_frame_burst: :infinity
           }
         } = state,
         _data
       ) do
    {:ok, state.backend_frame_tokens, state.backend_frame_tokens_at}
  end

  defp consume_backend_frames(
         %{
           config: %{
             max_websocket_frames_per_second: :infinity,
             max_websocket_frame_burst: burst
           }
         } = state,
         data
       ) do
    case count_wire_frames(websocket_buffer(state.websocket), data, burst) do
      {:ok, _count} -> {:ok, state.backend_frame_tokens, state.backend_frame_tokens_at}
      :limit_exceeded -> :limit_exceeded
    end
  end

  defp consume_backend_frames(
         %{
           config: %{
             max_websocket_frames_per_second: rate,
             max_websocket_frame_burst: burst
           }
         } = state,
         data
       ) do
    now = System.monotonic_time(:millisecond)

    tokens =
      refill_tokens(
        state.backend_frame_tokens,
        state.backend_frame_tokens_at,
        now,
        rate,
        burst
      )

    max_allowed = div(tokens, @frame_token_scale)

    case count_wire_frames(websocket_buffer(state.websocket), data, max_allowed) do
      {:ok, count} ->
        {:ok, tokens - count * @frame_token_scale, now}

      :limit_exceeded ->
        :limit_exceeded
    end
  end

  defp consume_client_frame(%{config: %{max_websocket_frames_per_second: :infinity}} = state) do
    {:ok, state}
  end

  defp consume_client_frame(
         %{
           config: %{
             max_websocket_frames_per_second: rate,
             max_websocket_frame_burst: burst
           }
         } = state
       ) do
    now = System.monotonic_time(:millisecond)

    tokens =
      refill_tokens(
        state.client_frame_tokens,
        state.client_frame_tokens_at,
        now,
        rate,
        burst
      )

    if tokens >= @frame_token_scale do
      {:ok,
       %{
         state
         | client_frame_tokens: tokens - @frame_token_scale,
           client_frame_tokens_at: now
       }}
    else
      :limit_exceeded
    end
  end

  defp refill_tokens(nil, _updated_at, _now, _rate, burst) do
    burst * @frame_token_scale
  end

  defp refill_tokens(tokens, updated_at, now, rate, burst) do
    elapsed = max(now - updated_at, 0)
    min(burst * @frame_token_scale, tokens + elapsed * rate)
  end

  defp websocket_buffer(%{buffer: buffer}) when is_binary(buffer), do: buffer
  defp websocket_buffer(_websocket), do: <<>>

  defp count_wire_frames(<<>>, data, max_allowed) do
    count_frames_in_binary(data, 0, max_allowed)
  end

  defp count_wire_frames(buffer, data, max_allowed) do
    buf_len = byte_size(buffer)

    header_bytes =
      if buf_len >= @max_wire_frame_header_bytes do
        binary_part(buffer, 0, @max_wire_frame_header_bytes)
      else
        take = min(@max_wire_frame_header_bytes - buf_len, byte_size(data))
        buffer <> binary_part(data, 0, take)
      end

    case parse_wire_frame_header(header_bytes) do
      :incomplete ->
        {:ok, 0}

      {:ok, header_len, payload_len} ->
        frame_len = header_len + payload_len
        total_available = buf_len + byte_size(data)

        cond do
          total_available < frame_len ->
            {:ok, 0}

          max_allowed < 1 ->
            :limit_exceeded

          frame_len >= buf_len ->
            consumed_from_data = frame_len - buf_len
            <<_::binary-size(^consumed_from_data), rest::binary>> = data
            count_frames_in_binary(rest, 1, max_allowed)

          true ->
            count_frames_in_binary(buffer <> data, 0, max_allowed)
        end
    end
  end

  defp parse_wire_frame_header(<<_::8, masked::1, 127::7, len::64, _rest::binary>>),
    do: {:ok, 10 + masked * 4, len}

  defp parse_wire_frame_header(<<_::8, masked::1, 126::7, len::16, _rest::binary>>),
    do: {:ok, 4 + masked * 4, len}

  defp parse_wire_frame_header(<<_::8, masked::1, len::7, _rest::binary>>) when len < 126,
    do: {:ok, 2 + masked * 4, len}

  defp parse_wire_frame_header(_incomplete), do: :incomplete

  defp count_frames_in_binary(
         <<_::8, 0::1, len::7, _::binary-size(len), rest::binary>>,
         count,
         max_allowed
       )
       when len < 126 do
    if count >= max_allowed,
      do: :limit_exceeded,
      else: count_frames_in_binary(rest, count + 1, max_allowed)
  end

  defp count_frames_in_binary(
         <<_::8, 0::1, 126::7, len::16, _::binary-size(len), rest::binary>>,
         count,
         max_allowed
       ) do
    if count >= max_allowed,
      do: :limit_exceeded,
      else: count_frames_in_binary(rest, count + 1, max_allowed)
  end

  defp count_frames_in_binary(
         <<_::8, 0::1, 127::7, len::64, _::binary-size(len), rest::binary>>,
         count,
         max_allowed
       ) do
    if count >= max_allowed,
      do: :limit_exceeded,
      else: count_frames_in_binary(rest, count + 1, max_allowed)
  end

  defp count_frames_in_binary(
         <<_::8, 1::1, len::7, _::32, _::binary-size(len), rest::binary>>,
         count,
         max_allowed
       )
       when len < 126 do
    if count >= max_allowed,
      do: :limit_exceeded,
      else: count_frames_in_binary(rest, count + 1, max_allowed)
  end

  defp count_frames_in_binary(
         <<_::8, 1::1, 126::7, len::16, _::32, _::binary-size(len), rest::binary>>,
         count,
         max_allowed
       ) do
    if count >= max_allowed,
      do: :limit_exceeded,
      else: count_frames_in_binary(rest, count + 1, max_allowed)
  end

  defp count_frames_in_binary(
         <<_::8, 1::1, 127::7, len::64, _::32, _::binary-size(len), rest::binary>>,
         count,
         max_allowed
       ) do
    if count >= max_allowed,
      do: :limit_exceeded,
      else: count_frames_in_binary(rest, count + 1, max_allowed)
  end

  defp count_frames_in_binary(_incomplete_or_empty, count, _max_allowed), do: {:ok, count}

  defp send_frame_to_backend(frame, state) do
    case Mint.WebSocket.encode(state.websocket, frame) do
      {:ok, websocket, data} ->
        case Mint.WebSocket.stream_request_body(state.conn, state.request_ref, data) do
          {:ok, conn} ->
            {:ok, %{state | conn: conn, websocket: websocket}}

          {:error, conn, reason} ->
            Logger.error("Failed to send frame to backend: #{inspect(reason)}")
            {:stop, :normal, %{state | conn: conn}}
        end

      {:error, websocket, reason} ->
        Logger.error("Failed to encode frame: #{inspect(reason)}")
        {:stop, :normal, %{state | websocket: websocket}}
    end
  end

  defp flush_pending_frames(state) when state.pending_frames == [] do
    {:ok, state}
  end

  defp flush_pending_frames(state) do
    Logger.debug("Flushing #{length(state.pending_frames)} pending frames")
    flush_frames_recursive(state.pending_frames, %{state | pending_frames: [], pending_bytes: 0})
  end

  defp flush_frames_recursive([], state), do: {:ok, state}

  defp flush_frames_recursive([frame | rest], state) do
    case send_frame_to_backend(frame, state) do
      {:ok, state} -> flush_frames_recursive(rest, state)
      other -> other
    end
  end

  defp buffer_pending_frame(frame, data, state) do
    pending_frames = length(state.pending_frames) + 1
    pending_bytes = state.pending_bytes + byte_size(data)

    if pending_frames > state.config.max_websocket_pending_frames or
         pending_bytes > state.config.max_websocket_pending_bytes do
      {:stop, :pending_message_limit, {1009, "message too large"}, state}
    else
      Logger.debug("Buffering frame until WebSocket upgrade completes")

      {:ok,
       %{state | pending_frames: state.pending_frames ++ [frame], pending_bytes: pending_bytes}}
    end
  end

  defp cancel_backend_upgrade_timer(%{backend_upgrade_timer: nil}), do: :ok

  defp cancel_backend_upgrade_timer(%{backend_upgrade_timer: timer}) do
    Process.cancel_timer(timer)
    :ok
  end

  defp backend_websocket_size_ok?(frames, websocket, config) do
    Enum.all?(frames, fn
      {:text, data} -> byte_size(data) <= config.max_websocket_frame_size
      {:binary, data} -> byte_size(data) <= config.max_websocket_frame_size
      {:ping, data} -> byte_size(data) <= 125
      {:pong, data} -> byte_size(data) <= 125
      {:close, _code, reason} when is_binary(reason) -> byte_size(reason) <= 123
      {:close, _code, _reason} -> true
      :close -> true
      {:error, _reason} -> false
    end) and websocket_buffer_bytes(websocket) <= config.max_websocket_frame_size
  end

  defp websocket_buffer_bytes(%{buffer: buffer, fragment: fragment}) do
    byte_size(buffer) + websocket_fragment_bytes(fragment)
  end

  defp websocket_buffer_bytes(_websocket), do: 0

  defp websocket_fragment_bytes(nil), do: 0

  defp websocket_fragment_bytes(frame) when is_tuple(frame) and tuple_size(frame) >= 4 do
    case elem(frame, 3) do
      data when is_binary(data) -> byte_size(data)
      data when is_list(data) -> IO.iodata_length(data)
      _other -> 0
    end
  end

  defp websocket_fragment_bytes(_frame), do: 0
end
