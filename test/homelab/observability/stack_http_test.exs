defmodule Homelab.Observability.StackHttpTest do
  use ExUnit.Case, async: false

  alias Homelab.Observability.StackHttp
  alias Homelab.StackDaemon

  # An app whose connections die once they are idle, as they do when HIAB leaves the
  # network: it answers one request on each, and closes it at the next.
  defp start_app! do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    start_supervised!({Task, fn -> accept(listener) end})
    StackDaemon.put_env(StackHttp, url: "http://127.0.0.1:#{port}/")
  end

  defp accept(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)
    {:ok, request} = :gen_tcp.recv(socket, 0)
    close? = request =~ ~r/^connection: close\r$/im

    head = if close?, do: "connection: close\r\n", else: ""
    :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n#{head}\r\nok")
    unless close?, do: :gen_tcp.recv(socket, 0)
    :gen_tcp.close(socket)
    accept(listener)
  end

  test "a request does not go over a connection an earlier one left behind" do
    start_app!()

    for _ <- 1..2 do
      assert StackHttp.get("app", :alerts, "/-/healthy") == {:ok, "ok"}
      assert StackHttp.post("app", :traces, "/", "", "application/x-protobuf") == {:ok, "ok"}
    end
  end
end
