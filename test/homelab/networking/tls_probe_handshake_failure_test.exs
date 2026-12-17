defmodule Homelab.Networking.TlsProbeHandshakeFailureTest do
  @moduledoc """
  What the probe returns when a server takes the connection and the TLS handshake fails.

  Driven by a local listener rather than a name that is meant not to resolve: whether
  such a name resolves is up to the host's resolver, and a search domain with a wildcard
  record turns it into a real host that completes the handshake.
  """
  use ExUnit.Case, async: true

  alias Homelab.Networking.TlsProbe

  # Accepts one connection, hands the first bytes it receives back to the test, and
  # answers in plaintext HTTP, as a server that does not speak TLS on the port would.
  defp plaintext_listener do
    test_pid = self()

    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(socket)

    spawn_link(fn ->
      {:ok, conn} = :gen_tcp.accept(socket)
      # No timeout of its own: the probe's bounds the wait, and a loaded machine can take
      # over a second to send the ClientHello after connecting.
      {:ok, received} = :gen_tcp.recv(conn, 0)
      send(test_pid, {:received, received})
      :ok = :gen_tcp.send(conn, "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\n\r\n")
      :gen_tcp.close(conn)
      :gen_tcp.close(socket)
    end)

    port
  end

  test "reports a handshake failure rather than raising" do
    port = plaintext_listener()

    assert {:error, {:handshake_failed, _}} =
             TlsProbe.inspect_domain("localhost", port: port, timeout: 5_000)

    # The failure is the handshake's: the probe reached the listener and opened with a
    # TLS handshake record (content type 22).
    assert_receive {:received, <<22, _rest::binary>>}, 5_000
  end
end
