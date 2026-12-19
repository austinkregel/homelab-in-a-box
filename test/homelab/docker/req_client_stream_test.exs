defmodule Homelab.Docker.ReqClientStreamTest do
  @moduledoc """
  A container's files stream through HIAB in pieces, and a stream cut short is never taken
  for a whole one.
  """
  use ExUnit.Case, async: false

  alias Homelab.Docker.ReqClient

  setup do
    bypass = Bypass.open()
    Application.put_env(:homelab, ReqClient, base_url: "http://localhost:#{bypass.port}")
    ReqClient.reset_api_version_cache()

    on_exit(fn ->
      Application.delete_env(:homelab, ReqClient)
      ReqClient.reset_api_version_cache()
    end)

    Bypass.stub(bypass, "GET", "/version", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, ~s({"ApiVersion":"1.47","MinAPIVersion":"1.24"}))
    end)

    {:ok, bypass: bypass}
  end

  defp on(bypass, fun) do
    Bypass.stub(bypass, "GET", "/v1.47/containers/a/archive", fun)
    Bypass.stub(bypass, "PUT", "/v1.47/containers/a/archive", fun)
  end

  defp collect, do: fn chunk, acc -> {:cont, acc <> chunk} end

  defp send_chunks(conn, chunks) do
    conn = Plug.Conn.send_chunked(conn, 200)
    Enum.reduce(chunks, conn, fn chunk, conn -> elem(Plug.Conn.chunk(conn, chunk), 1) end)
  end

  describe "get_stream/4" do
    test "folds over the body as it was sent, whatever its type says", %{bypass: bypass} do
      on(bypass, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/x-tar")
        |> send_chunks(["one ", "two ", "three"])
      end)

      assert ReqClient.get_stream("/containers/a/archive", "", collect()) ==
               {:ok, "one two three"}
    end

    test "stops when the fold does, with its reason", %{bypass: bypass} do
      on(bypass, &send_chunks(&1, ["one", "two"]))

      assert ReqClient.get_stream("/containers/a/archive", 0, fn _chunk, _acc ->
               {:halt, :enough}
             end) == {:error, :enough}
    end

    test "gives the daemon's error rather than folding over it", %{bypass: bypass} do
      on(bypass, &Plug.Conn.resp(&1, 404, ~s({"message":"no such container"})))

      assert {:error, {:not_found, body}} =
               ReqClient.get_stream("/containers/a/archive", "", fn _chunk, _acc -> flunk() end)

      assert body =~ "no such container"

      on(bypass, &Plug.Conn.resp(&1, 500, "broken"))

      assert ReqClient.get_stream("/containers/a/archive", "", collect()) ==
               {:error, {:http_error, 500, "broken"}}
    end

    test "fails when the connection ends before the body does" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      Application.put_env(:homelab, ReqClient, base_url: "http://localhost:#{port}")

      server =
        Task.async(fn ->
          for body <- [
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 51\r\n" <>
                  "connection: close\r\n\r\n" <>
                  ~s({"ApiVersion":"1.47","MinAPIVersion":"1.24"}       ),
                "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n3\r\none\r\n"
              ] do
            {:ok, socket} = :gen_tcp.accept(listener)
            {:ok, _request} = :gen_tcp.recv(socket, 0)
            :ok = :gen_tcp.send(socket, body)
            :ok = :gen_tcp.close(socket)
          end
        end)

      assert {:error, {:connection_error, _reason}} =
               ReqClient.get_stream("/containers/a/archive", "", collect())

      Task.await(server)
    end
  end

  describe "put_stream/3" do
    test "sends each chunk and answers :ok", %{bypass: bypass} do
      test = self()

      on(bypass, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:body, body, Plug.Conn.get_req_header(conn, "content-type")})
        Plug.Conn.resp(conn, 200, "")
      end)

      chunks = Stream.map(1..3, &"part #{&1} ")
      assert ReqClient.put_stream("/containers/a/archive", chunks) == :ok
      assert_receive {:body, "part 1 part 2 part 3 ", ["application/x-tar"]}
    end

    test "gives the daemon's refusal", %{bypass: bypass} do
      on(bypass, fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)
        Plug.Conn.resp(conn, 500, "device or resource busy")
      end)

      assert ReqClient.put_stream("/containers/a/archive", ["x"]) ==
               {:error, {:http_error, 500, "device or resource busy"}}
    end

    test "an error while producing a chunk reaches the caller", %{bypass: bypass} do
      Bypass.pass(bypass)

      on(bypass, fn conn ->
        conn |> Plug.Conn.read_body() |> elem(2) |> Plug.Conn.resp(400, "")
      end)

      chunks =
        Stream.map(1..2, fn
          1 -> "fine"
          2 -> raise Homelab.Backups.ReadError, reason: {:frame_tampered, 1}
        end)

      assert_raise Homelab.Backups.ReadError, fn ->
        ReqClient.put_stream("/containers/a/archive", chunks)
      end
    end
  end
end
