defmodule ReverseIt.WebSocketFrameRateLimitTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias ReverseIt.WebSocketProxy

  test "defaults and validates max_websocket_frames_per_second and max_websocket_frame_burst" do
    {:ok, config} =
      ReverseIt.Config.parse(name: ReverseIt.TestFinch, backend: "ws://localhost:4001")

    assert config.max_websocket_frames_per_second == 1_000
    assert config.max_websocket_frame_burst == 1_000

    {:ok, custom} =
      ReverseIt.Config.parse(
        name: ReverseIt.TestFinch,
        backend: "ws://localhost:4001",
        max_websocket_frames_per_second: 250
      )

    assert custom.max_websocket_frames_per_second == 250
    assert custom.max_websocket_frame_burst == 250

    {:ok, unlimited} =
      ReverseIt.Config.parse(
        name: ReverseIt.TestFinch,
        backend: "ws://localhost:4001",
        max_websocket_frames_per_second: :infinity
      )

    assert unlimited.max_websocket_frames_per_second == :infinity
    assert unlimited.max_websocket_frame_burst == :infinity

    {:ok, burst_only} =
      ReverseIt.Config.parse(
        name: ReverseIt.TestFinch,
        backend: "ws://localhost:4001",
        max_websocket_frames_per_second: :infinity,
        max_websocket_frame_burst: 64
      )

    assert burst_only.max_websocket_frames_per_second == :infinity
    assert burst_only.max_websocket_frame_burst == 64

    assert {:error,
            "max_websocket_frame_burst must be a positive integer when max_websocket_frames_per_second is finite"} =
             ReverseIt.Config.parse(
               name: ReverseIt.TestFinch,
               backend: "ws://localhost:4001",
               max_websocket_frames_per_second: 100,
               max_websocket_frame_burst: :infinity
             )

    for invalid <- [0, -1, nil, "100"] do
      assert {:error, "max_websocket_frames_per_second must be a positive integer or :infinity"} =
               ReverseIt.Config.parse(
                 name: ReverseIt.TestFinch,
                 backend: "ws://localhost:4001",
                 max_websocket_frames_per_second: invalid
               )

      assert {:error, "max_websocket_frame_burst must be a positive integer or :infinity"} =
               ReverseIt.Config.parse(
                 name: ReverseIt.TestFinch,
                 backend: "ws://localhost:4001",
                 max_websocket_frame_burst: invalid
               )
    end
  end

  test "rejects backend empty-frame bursts exceeding the per-second rate and burst budget" do
    state = open_proxy(max_websocket_frames_per_second: 100, max_websocket_frame_burst: 50)
    burst_30 = :binary.copy(<<0x82, 0x00>>, 30)

    assert {:push, frames, state} = deliver(burst_30, state)
    assert length(frames) == 30

    assert {:stop, :backend_frame_rate_limit, {1008, "frame rate limit exceeded"}, _state} =
             deliver(burst_30, state)
  end

  test "aborts a massive single-read empty-frame storm before Mint.WebSocket.decode" do
    state = open_proxy()
    storm = :binary.copy(<<0x82, 0x00>>, 32_768)

    {us, result} = :timer.tc(fn -> deliver(storm, state) end)

    assert {:stop, :backend_frame_rate_limit, {1008, "frame rate limit exceeded"}, _state} =
             result

    # Pre-decode early abort should take microseconds, not milliseconds.
    assert us < 50_000
  end

  test "counts empty non-FIN continuation frames even though Mint.WebSocket.decode emits no messages" do
    state = open_proxy(max_websocket_frames_per_second: 50, max_websocket_frame_burst: 20)
    continuation_storm = <<0x02, 0x00>> <> :binary.copy(<<0x00, 0x00>>, 20)

    assert {:stop, :backend_frame_rate_limit, {1008, "frame rate limit exceeded"}, _state} =
             deliver(continuation_storm, state)
  end

  test "refills the monotonic-clock token bucket over time" do
    state = open_proxy(max_websocket_frames_per_second: 200, max_websocket_frame_burst: 10)
    ten_frames = :binary.copy(<<0x81, 1, "a">>, 10)
    four_frames = :binary.copy(<<0x81, 1, "b">>, 4)

    assert {:push, frames, state} = deliver(ten_frames, state)
    assert length(frames) == 10

    assert {:stop, :backend_frame_rate_limit, {1008, "frame rate limit exceeded"}, _} =
             deliver(<<0x81, 1, "x">>, state)

    # 30ms at 200 frames/sec refills 6 tokens.
    Process.sleep(30)
    assert {:push, frames, _state} = deliver(four_frames, state)
    assert length(frames) == 4
  end

  test "counts frames split across TCP reads accurately without charging partial reads" do
    state = open_proxy(max_websocket_frames_per_second: 10, max_websocket_frame_burst: 2)

    # Split 1: header itself is split (< 14 byte buffer).
    assert {:ok, state} = deliver(<<0x81>>, state)
    assert {:ok, state} = deliver(<<5, "he">>, state)
    assert {:push, [{:text, "hello"}], state} = deliver("llo", state)

    # Split 2: buffer >= 14 bytes (payload split across reads) followed by 2 frames in the completing read.
    payload = :binary.copy("z", 30)
    assert {:ok, state} = deliver(<<0x82, 30, binary_part(payload, 0, 20)::binary>>, state)

    # Completing frame 2 + 1 extra frame in the same read exceeds the 1 remaining token.
    assert {:stop, :backend_frame_rate_limit, {1008, "frame rate limit exceeded"}, _} =
             deliver(binary_part(payload, 20, 10) <> <<0x82, 0>>, state)

    # Completing just frame 2 succeeds (1 token remaining).
    assert {:push, [{:binary, ^payload}], _state} =
             deliver(binary_part(payload, 20, 10), state)
  end

  test "rate limits client data and ping/pong control frames while still allowing close" do
    state = open_proxy(max_websocket_frames_per_second: 10, max_websocket_frame_burst: 3)

    assert {:ok, state} = WebSocketProxy.handle_in({"a", opcode: :text}, state)
    assert {:ok, state} = WebSocketProxy.handle_control({"p", opcode: :ping}, state)
    assert {:ok, state} = WebSocketProxy.handle_control({"q", opcode: :pong}, state)

    assert {:stop, :frame_rate_limit, {1008, "frame rate limit exceeded"}, _} =
             WebSocketProxy.handle_in({"b", opcode: :text}, state)

    assert {:stop, :frame_rate_limit, {1008, "frame rate limit exceeded"}, _} =
             WebSocketProxy.handle_control({"p2", opcode: :ping}, state)

    # Close must still work cleanly even with zero tokens remaining.
    assert {:stop, :normal, _} = WebSocketProxy.handle_control({"", opcode: :close}, state)
  end

  test "supports :infinity rate limit and optional burst-only per-read cap" do
    unlimited = open_proxy(max_websocket_frames_per_second: :infinity)
    burst_1200 = :binary.copy(<<0x82, 0x00>>, 1_200)
    assert {:push, frames, _} = deliver(burst_1200, unlimited)
    assert length(frames) == 1_200

    burst_only =
      open_proxy(max_websocket_frames_per_second: :infinity, max_websocket_frame_burst: 5)

    assert {:push, five, burst_only} = deliver(:binary.copy(<<0x82, 0x00>>, 5), burst_only)
    assert length(five) == 5

    assert {:stop, :backend_frame_rate_limit, {1008, "frame rate limit exceeded"}, _} =
             deliver(:binary.copy(<<0x82, 0x00>>, 6), burst_only)
  end

  test "end-to-end: proxy closes client with 1008 when backend sends an empty-frame flood" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, backend_port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    parent = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, request} = :gen_tcp.recv(socket, 0, 2_000)
         [_, key] = Regex.run(~r/sec-websocket-key: ([^\r]+)/i, request)
         accept = :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")

         :ok =
           :gen_tcp.send(socket, [
             "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n",
             "Sec-WebSocket-Accept: ",
             Base.encode64(accept),
             "\r\n\r\n"
           ])

         :ok = :gen_tcp.send(socket, :binary.copy(<<0x82, 0x00>>, 1_200))
         send(parent, {:backend_closed, :gen_tcp.recv(socket, 0, 2_000)})
         :gen_tcp.close(socket)
       end}
    )

    proxy_port =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug:
             {ReverseIt,
              name: ReverseIt.TestFinch,
              backend: "ws://127.0.0.1:#{backend_port}",
              max_websocket_frames_per_second: 1_000},
           scheme: :http,
           port: 0,
           thousand_island_options: [silent_terminate_on_error: true]},
          id: {:ws_rate_limit_proxy, make_ref()}
        )
      )
      |> TestHelper.listener_port()

    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", proxy_port)
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, "/ws", [])
    {:ok, conn, websocket} = await_client_upgrade(conn, ref, 2_000)

    assert {:close, 1008, "frame rate limit exceeded"} =
             await_close_frame(conn, websocket, ref, 2_000)

    assert_receive {:backend_closed, {:error, :closed}}, 2_000
    Mint.HTTP.close(conn)
  end

  defp open_proxy(opts \\ []) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    start_supervised!(
      Supervisor.child_spec(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)
           {:ok, request} = :gen_tcp.recv(socket, 0, 1_000)
           [_, key] = Regex.run(~r/sec-websocket-key: ([^\r]+)/i, request)
           accept = :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")

           :ok =
             :gen_tcp.send(socket, [
               "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n",
               "Sec-WebSocket-Accept: ",
               Base.encode64(accept),
               "\r\n\r\n"
             ])

           drain_until_closed(socket)
         end},
        id: {:ws_rate_limit_backend, make_ref()}
      )
    )

    config =
      ReverseIt.init([backend: "http://127.0.0.1:#{port}", name: ReverseIt.TestFinch] ++ opts)

    client = %{headers: [], remote_ip: "127.0.0.1", scheme: "http", host: "localhost"}
    {:ok, state, _headers} = ReverseIt.WebSocketHandshake.open(config, client, "/", "")
    on_exit(fn -> Mint.HTTP.close(state.conn) end)
    state
  end

  defp drain_until_closed(socket) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, _} -> drain_until_closed(socket)
      {:error, _} -> :gen_tcp.close(socket)
    end
  end

  defp deliver(data, state) do
    WebSocketProxy.handle_info({:tcp, Mint.HTTP.get_socket(state.conn), data}, state)
  end

  defp await_client_upgrade(conn, ref, timeout, status \\ nil, headers \\ nil) do
    socket = Mint.HTTP.get_socket(conn)

    receive do
      message when elem(message, 1) == socket ->
        {:ok, conn, responses} = Mint.WebSocket.stream(conn, message)

        {status, headers, done?} =
          Enum.reduce(responses, {status, headers, false}, fn
            {:status, ^ref, s}, {_s, h, d} -> {s, h, d}
            {:headers, ^ref, h}, {s, _h, d} -> {s, h, d}
            {:done, ^ref}, {s, h, _d} -> {s, h, true}
            _, acc -> acc
          end)

        if done? do
          {:ok, conn, websocket} = Mint.WebSocket.new(conn, ref, status, headers)
          {:ok, conn, websocket}
        else
          await_client_upgrade(conn, ref, timeout, status, headers)
        end
    after
      timeout -> flunk("timed out waiting for client WebSocket upgrade")
    end
  end

  defp await_close_frame(conn, websocket, ref, timeout) do
    socket = Mint.HTTP.get_socket(conn)

    receive do
      message when elem(message, 1) == socket ->
        case Mint.WebSocket.stream(conn, message) do
          {:ok, conn, responses} ->
            case Enum.find_value(responses, fn
                   {:data, ^ref, data} -> data
                   _ -> nil
                 end) do
              nil ->
                await_close_frame(conn, websocket, ref, timeout)

              data ->
                {:ok, websocket, frames} = Mint.WebSocket.decode(websocket, data)

                case Enum.find(frames, &match?({:close, _, _}, &1)) do
                  nil -> await_close_frame(conn, websocket, ref, timeout)
                  close_frame -> close_frame
                end
            end

          {:error, _conn, reason, _} ->
            flunk("WebSocket failed before close frame: #{inspect(reason)}")
        end
    after
      timeout -> flunk("timed out waiting for close frame")
    end
  end
end
