defmodule ReverseIt.ResponseDeadlineTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  test "upstream_response_timeout defaults to :infinity and validates numeric bounds" do
    {:ok, config} =
      ReverseIt.Config.parse(name: ReverseIt.TestFinch, backend: "http://localhost:4001")

    assert config.upstream_response_timeout == :infinity

    for valid <- [0, 1, 5_000, :infinity] do
      assert {:ok, parsed} =
               ReverseIt.Config.parse(
                 name: ReverseIt.TestFinch,
                 backend: "http://localhost:4001",
                 upstream_response_timeout: valid
               )

      assert parsed.upstream_response_timeout == valid
    end

    for invalid <- [-1, nil, "1000", 1.5] do
      assert {:error, "upstream_response_timeout must be a non-negative integer or :infinity"} =
               ReverseIt.Config.parse(
                 name: ReverseIt.TestFinch,
                 backend: "http://localhost:4001",
                 upstream_response_timeout: invalid
               )
    end
  end

  test "one_shot: response_header_timeout enforces a wall-clock deadline against byte-by-byte header drips" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    parent = self()

    start_supervised!({Task,
     fn ->
       for index <- 1..2 do
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, _req} = :gen_tcp.recv(socket, 0, 2_000)

         # Drip 1 byte every 15ms (~600ms total for the full header block),
         # exceeding the 60ms wall-clock response_header_timeout.
         response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"

         result =
           Enum.reduce_while(for(<<b::binary-size(1) <- response>>, do: b), :ok, fn byte, :ok ->
             Process.sleep(15)

             case :gen_tcp.send(socket, byte) do
               :ok -> {:cont, :ok}
               {:error, reason} -> {:halt, {:error, reason}}
             end
           end)

         send(parent, {:drip_stopped, index, result})
         :gen_tcp.close(socket)
       end
     end})

    config =
      ReverseIt.init(
        name: ReverseIt.TestFinch,
        backend: "http://127.0.0.1:#{port}",
        upstream_connection: :one_shot,
        response_header_timeout: 60,
        upstream_idle_timeout: 5_000
      )

    started = System.monotonic_time(:millisecond)

    assert {:error, {:response_headers, %Mint.TransportError{reason: :timeout}}, conn, nil} =
             ReverseIt.request(Plug.Test.conn(:get, "/drip"), config)

    elapsed = System.monotonic_time(:millisecond) - started
    assert conn.state == :unset
    assert elapsed >= 50 and elapsed < 450
    assert_receive {:drip_stopped, 1, _}, 2_000

    call_started = System.monotonic_time(:millisecond)
    call_conn = Plug.Test.conn(:get, "/drip") |> ReverseIt.call(config)
    call_elapsed = System.monotonic_time(:millisecond) - call_started
    assert call_conn.status == 504
    assert call_elapsed >= 50 and call_elapsed < 450
    assert_receive {:drip_stopped, 2, _}, 2_000
  end

  for mode <- [:one_shot, :pooled] do
    @mode mode

    test "#{mode}: response_header_timeout bounds repeated 103 Early Hints responses" do
      pool_name = :"#{__MODULE__}.EarlyHints.#{@mode}"
      start_supervised!({ReverseIt, name: pool_name, pool_size: 1})

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)

      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)
           {:ok, _req} = :gen_tcp.recv(socket, 0, 2_000)

           Enum.reduce_while(1..40, :ok, fn _, :ok ->
             Process.sleep(25)

             case :gen_tcp.send(socket, "HTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\n") do
               :ok -> {:cont, :ok}
               {:error, _} -> {:halt, :closed}
             end
           end)

           :gen_tcp.close(socket)
         end}
      )

      config =
        ReverseIt.init(
          name: pool_name,
          backend: "http://127.0.0.1:#{port}",
          upstream_connection: @mode,
          response_header_timeout: 100,
          upstream_idle_timeout: 5_000
        )

      started = System.monotonic_time(:millisecond)

      assert {:error, {:response_headers, %Mint.TransportError{reason: :timeout}}, conn, nil} =
               ReverseIt.request(Plug.Test.conn(:get, "/early-hints-loop"), config)

      elapsed = System.monotonic_time(:millisecond) - started
      assert conn.state == :unset
      assert elapsed >= 90 and elapsed < 600
    end
  end

  test "one_shot: upstream_response_timeout bounds slow body drips while keeping response_header_timeout separate" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, _req} = :gen_tcp.recv(socket, 0, 2_000)
         :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 40\r\n\r\n")

         Enum.reduce_while(1..40, :ok, fn _, :ok ->
           Process.sleep(25)

           case :gen_tcp.send(socket, "x") do
             :ok -> {:cont, :ok}
             {:error, _} -> {:halt, :closed}
           end
         end)

         :gen_tcp.close(socket)
       end}
    )

    config =
      ReverseIt.init(
        name: ReverseIt.TestFinch,
        backend: "http://127.0.0.1:#{port}",
        upstream_connection: :one_shot,
        response_header_timeout: 5_000,
        upstream_idle_timeout: 5_000,
        upstream_response_timeout: 120
      )

    started = System.monotonic_time(:millisecond)

    assert {:error, %Mint.TransportError{reason: :timeout}, conn, _} =
             ReverseIt.request(
               Plug.Test.conn(:get, "/slow-body"),
               config,
               response_handler:
                 {ReverseIt.TestResponseHandler, %{owner: self(), mode: {:buffer, 1024}}}
             )

    elapsed = System.monotonic_time(:millisecond) - started
    assert conn.state == :unset
    assert elapsed >= 100 and elapsed < 600
  end

  test "pooled: upstream_response_timeout bounds header drips and releases the pool slot" do
    pool_name = :"#{__MODULE__}.PooledDeadlineFinch"
    start_supervised!({ReverseIt, name: pool_name, pool_size: 1})

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    start_supervised!({Task,
     fn ->
       # Request 1: drip headers 1 byte every 25ms.
       {:ok, first} = :gen_tcp.accept(listener)
       {:ok, _req} = :gen_tcp.recv(first, 0, 2_000)
       response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"

       Enum.reduce_while(for(<<b::binary-size(1) <- response>>, do: b), :ok, fn byte, :ok ->
         Process.sleep(25)

         case :gen_tcp.send(first, byte) do
           :ok -> {:cont, :ok}
           {:error, _} -> {:halt, :closed}
         end
       end)

       :gen_tcp.close(first)

       # Request 2 & 3: verify the pool slot was released and normal keep-alive reuse still works.
       {:ok, second} = :gen_tcp.accept(listener)
       {:ok, _req} = :gen_tcp.recv(second, 0, 2_000)
       :ok = :gen_tcp.send(second, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none")
       {:ok, _req} = :gen_tcp.recv(second, 0, 2_000)
       :ok = :gen_tcp.send(second, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\ntwo")
       :gen_tcp.close(second)
     end})

    config =
      ReverseIt.init(
        name: pool_name,
        backend: "http://127.0.0.1:#{port}",
        upstream_connection: :pooled,
        upstream_idle_timeout: 5_000,
        upstream_response_timeout: 120
      )

    started = System.monotonic_time(:millisecond)

    assert {:error, %Finch.TransportError{reason: :timeout}, conn, nil} =
             ReverseIt.request(Plug.Test.conn(:get, "/slow-pooled-headers"), config)

    elapsed = System.monotonic_time(:millisecond) - started
    assert conn.state == :unset
    assert elapsed >= 100 and elapsed < 600

    # Pool slot is free and normal keep-alive reuse works across requests 2 and 3.
    first_ok = Plug.Test.conn(:get, "/ok-1") |> ReverseIt.call(config)
    second_ok = Plug.Test.conn(:get, "/ok-2") |> ReverseIt.call(config)
    assert first_ok.status == 200 and first_ok.resp_body == "one"
    assert second_ok.status == 200 and second_ok.resp_body == "two"
  end

  test "one_shot: default :infinity upstream_response_timeout still allows streaming longer than response_header_timeout" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, _req} = :gen_tcp.recv(socket, 0, 2_000)
         :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabc")
         Process.sleep(100)
         :ok = :gen_tcp.send(socket, "def")
         :gen_tcp.close(socket)
       end}
    )

    config =
      ReverseIt.init(
        name: ReverseIt.TestFinch,
        backend: "http://127.0.0.1:#{port}",
        upstream_connection: :one_shot,
        response_header_timeout: 60,
        upstream_idle_timeout: 1_000
      )

    conn = Plug.Test.conn(:get, "/stream") |> ReverseIt.call(config)
    assert conn.status == 200
    assert conn.resp_body == "abcdef"
  end

  test "websocket backend upgrade enforces wall-clock deadline against slow header drips" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, _req} = :gen_tcp.recv(socket, 0, 2_000)
         response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n"

         Enum.reduce_while(for(<<b::binary-size(1) <- response>>, do: b), :ok, fn byte, :ok ->
           Process.sleep(25)

           case :gen_tcp.send(socket, byte) do
             :ok -> {:cont, :ok}
             {:error, _} -> {:halt, :closed}
           end
         end)

         :gen_tcp.close(socket)
       end}
    )

    config =
      ReverseIt.init(
        name: ReverseIt.TestFinch,
        backend: "http://127.0.0.1:#{port}",
        websocket_backend_upgrade_timeout: 100
      )

    client = %{headers: [], remote_ip: "127.0.0.1", scheme: "http", host: "localhost"}
    started = System.monotonic_time(:millisecond)

    assert {:error, :backend_upgrade_timeout} =
             ReverseIt.WebSocketHandshake.open(config, client, "/ws", "")

    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed >= 90 and elapsed < 600
  end
end
