defmodule Homelab.Docker.ReqClientStreamLinesTest do
  @moduledoc """
  A progress stream (pull, push, build) that carries a line the client cannot read, or
  that ends part way through one, fails the call.

  The daemon writes every message as one JSON object followed by `\\r\\n`; a 27.5 daemon
  did so for pulls, a push and classic and BuildKit builds, failed and successful. So a
  line that is not JSON is one the daemon did not write whole, and it may be the
  `{"error": …}` that reports the failure.
  """

  # async: false: it sets the client's base URL in the app env and seeds the version cache.
  use ExUnit.Case, async: false

  alias Homelab.Docker.ReqClient

  setup do
    :persistent_term.put({ReqClient, :api_version}, "v1.47")

    on_exit(fn ->
      Application.delete_env(:homelab, ReqClient)
      ReqClient.reset_api_version_cache()
    end)

    :ok
  end

  defp bypass_stream(chunks) do
    bypass = Bypass.open()
    Application.put_env(:homelab, ReqClient, base_url: "http://localhost:#{bypass.port}")

    Bypass.expect(bypass, "POST", "/v1.47/images/create", fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce(chunks, conn, fn chunk, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, chunk)
        conn
      end)
    end)
  end

  @pull "/images/create?fromImage=localhost:5000/probe&tag=1"

  test "a line that is not JSON fails the stream" do
    bypass_stream([
      ~s|{"status":"Pulling from probe","id":"1"}\r\n|,
      "<html>502 Bad Gateway</html>\r\n",
      ~s|{"status":"Status: Downloaded newer image for probe:1"}\r\n|
    ])

    assert {:error, {:undecodable_stream_line, "<html>502 Bad Gateway</html>"}} =
             ReqClient.post_stream(@pull)
  end

  test "a stream that ends part way through a line fails" do
    bypass_stream([
      ~s|{"status":"Pulling fs layer","id":"1"}\r\n|,
      ~s|{"errorDetail":{"message":"no sp|
    ])

    assert {:error, {:undecodable_stream_line, ~s|{"errorDetail":{"message":"no sp|}} =
             ReqClient.post_stream(@pull)
  end

  test "every line decoded is handed to on_event, and blank lines are not lines" do
    bypass_stream([
      ~s|{"status":"Pulling from probe","id":"1"}\r\n\r\n|,
      ~s|{"status":"Status: Image is up to date for probe:1"}\r\n|
    ])

    test_pid = self()

    assert :ok = ReqClient.post_stream(@pull, on_event: &send(test_pid, {:event, &1}))
    assert_received {:event, %{"status" => "Pulling from probe"}}
    assert_received {:event, %{"status" => "Status: Image is up to date for probe:1"}}
    refute_received {:event, _}
  end

  # A daemon that dies mid-write closes the connection without chunked encoding's last
  # chunk.
  test "a connection that drops part way through a stream is an error" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    Application.put_env(:homelab, ReqClient, base_url: "http://127.0.0.1:#{port}")

    server =
      Task.async(fn ->
        {:ok, sock} = :gen_tcp.accept(listen)
        {:ok, _request} = :gen_tcp.recv(sock, 0)
        partial = ~s|{"status":"Pulling fs layer","id":"1"}\r\n{"errorDetail":{"mess|
        size = Integer.to_string(byte_size(partial), 16)

        :ok =
          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
              "transfer-encoding: chunked\r\n\r\n#{size}\r\n#{partial}\r\n"
          )

        :ok = :gen_tcp.close(sock)
      end)

    assert {:error, {:connection_error, %{reason: :closed}}} = ReqClient.post_stream(@pull)
    Task.await(server)
  end
end
