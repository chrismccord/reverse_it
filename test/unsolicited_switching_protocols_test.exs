defmodule ReverseIt.UnsolicitedSwitchingProtocolsTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  for mode <- [:pooled, :one_shot] do
    @mode mode

    test "#{mode}: rejects unsolicited 101 responses with 502 and does not invoke response handler headers" do
      pool_name = :"#{__MODULE__}.#{@mode}.Finch"
      start_supervised!({ReverseIt, name: pool_name, pool_size: 1})

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)

      parent = self()

      start_supervised!(
        {Task,
         fn ->
           for index <- 1..2 do
             {:ok, socket} = :gen_tcp.accept(listener)
             {:ok, _req} = :gen_tcp.recv(socket, 0, 2_000)

             :ok =
               :gen_tcp.send(
                 socket,
                 "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n"
               )

             send(parent, {:upstream_closed, index, :gen_tcp.recv(socket, 0, 2_000)})
             :gen_tcp.close(socket)
           end
         end}
      )

      config =
        ReverseIt.init(
          name: pool_name,
          backend: "http://127.0.0.1:#{port}",
          upstream_connection: @mode
        )

      call_conn = Plug.Test.conn(:get, "/regular") |> ReverseIt.call(config)
      assert call_conn.status == 502
      assert call_conn.resp_body == "Bad Gateway: Unexpected switching protocols"
      assert_receive {:upstream_closed, 1, {:error, :closed}}, 2_000

      assert {:error, :unexpected_switching_protocols, req_conn, state} =
               ReverseIt.request(
                 Plug.Test.conn(:get, "/regular"),
                 config,
                 response_handler:
                   {ReverseIt.TestResponseHandler, %{owner: self(), mode: :passthrough}}
               )

      assert req_conn.state == :unset
      refute_received {:headers, _, _}
      assert_receive {:terminated, {:error, :unexpected_switching_protocols}, ^state}
      assert_receive {:upstream_closed, 2, {:error, :closed}}, 2_000
    end
  end

  test "pooled: closes the upgraded upstream socket instead of returning it to the pool" do
    pool_name = :"#{__MODULE__}.PoolHygieneFinch"
    start_supervised!({ReverseIt, name: pool_name, pool_size: 1})

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    parent = self()

    start_supervised!({Task,
     fn ->
       # First connection replies with unsolicited 101 plus raw trailing protocol bytes
       # and intentionally omits Connection: close.
       {:ok, first} = :gen_tcp.accept(listener)
       {:ok, _req} = :gen_tcp.recv(first, 0, 2_000)

       :ok =
         :gen_tcp.send(
           first,
           "HTTP/1.1 101 Switching Protocols\r\nUpgrade: custom\r\n\r\nRAW_PROTOCOL_BYTES"
         )

       send(parent, {:first_closed, :gen_tcp.recv(first, 0, 2_000)})
       :gen_tcp.close(first)

       # Second request must get a brand-new connection, not the desynchronized one.
       {:ok, second} = :gen_tcp.accept(listener)
       {:ok, _req} = :gen_tcp.recv(second, 0, 2_000)

       :ok =
         :gen_tcp.send(
           second,
           "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
         )

       :gen_tcp.close(second)
     end})

    config =
      ReverseIt.init(
        name: pool_name,
        backend: "http://127.0.0.1:#{port}",
        upstream_connection: :pooled
      )

    first_conn = Plug.Test.conn(:get, "/first") |> ReverseIt.call(config)
    assert first_conn.status == 502
    assert_receive {:first_closed, {:error, :closed}}, 2_000

    second_conn = Plug.Test.conn(:get, "/second") |> ReverseIt.call(config)
    assert second_conn.status == 200
    assert second_conn.resp_body == "ok"
  end

  test "non-websocket upgrade request does not relay an upstream 101" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, _req} = :gen_tcp.recv(socket, 0, 2_000)

         :ok =
           :gen_tcp.send(
             socket,
             "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n"
           )

         :gen_tcp.close(socket)
       end}
    )

    config =
      ReverseIt.init(
        name: ReverseIt.TestFinch,
        backend: "http://127.0.0.1:#{port}",
        upstream_connection: :one_shot
      )

    conn =
      Plug.Test.conn(:get, "/h2c")
      |> Plug.Conn.put_req_header("connection", "Upgrade")
      |> Plug.Conn.put_req_header("upgrade", "h2c")
      |> ReverseIt.call(config)

    assert conn.status == 502
  end

  test "informational 103 Early Hints followed by 200 OK still succeeds" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, _req} = :gen_tcp.recv(socket, 0, 2_000)

         :ok =
           :gen_tcp.send(
             socket,
             "HTTP/1.1 103 Early Hints\r\nLink: </app.css>; rel=preload\r\n\r\n" <>
               "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
           )

         :gen_tcp.close(socket)
       end}
    )

    config =
      ReverseIt.init(
        name: ReverseIt.TestFinch,
        backend: "http://127.0.0.1:#{port}",
        upstream_connection: :one_shot
      )

    conn = Plug.Test.conn(:get, "/hints") |> ReverseIt.call(config)
    assert conn.status == 200
    assert conn.resp_body == "ok"
  end
end
