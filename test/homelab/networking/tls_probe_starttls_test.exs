defmodule Homelab.Networking.TlsProbeStarttlsTest do
  @moduledoc """
  The Postgres STARTTLS negotiation the probe performs before handshaking.

  A plain `:ssl.connect/4` against a Traefik TCP route would probably succeed, because
  Traefik falls through to normal TLS when the first bytes are not an SSLRequest. That
  makes it the wrong probe: it would report a healthy route for a configuration no
  `libpq` client can actually get through. These tests drive a local listener rather than
  the internet, so unlike the rest of `TlsProbeTest` they are not tagged `:integration`.
  """
  use ExUnit.Case, async: true

  alias Homelab.Networking.TlsProbe

  # What libpq sends: a 4-byte length of 8, then the SSLRequest request code.
  @ssl_request <<8::32, 80_877_103::32>>

  # Accepts one connection, hands the first 8 bytes back to the test, and replies with
  # `reply`. Returns the port it is listening on.
  defp listener(reply) do
    test_pid = self()

    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        packet: :raw,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(socket)

    spawn_link(fn ->
      {:ok, conn} = :gen_tcp.accept(socket)
      {:ok, received} = :gen_tcp.recv(conn, 8, 1_000)
      send(test_pid, {:received, received})
      if reply, do: :gen_tcp.send(conn, reply)
      # Held open until the probe's socket closes, so the probe's next read is the reply
      # rather than a closed socket.
      _ = :gen_tcp.recv(conn, 0)
      :gen_tcp.close(conn)
      :gen_tcp.close(socket)
    end)

    port
  end

  test "sends the SSLRequest libpq sends" do
    port = listener("N")

    TlsProbe.inspect_domain("localhost", port: port, starttls: :postgres, timeout: 1_000)

    assert_receive {:received, @ssl_request}, 1_000
  end

  # `N` is a well-formed refusal: the server understood the request and does not offer
  # TLS. Distinguished from a socket error because it means the route IS reaching
  # something that speaks Postgres.
  test "an explicit refusal is reported as such" do
    port = listener("N")

    assert {:error, {:handshake_failed, :starttls_refused}} =
             TlsProbe.inspect_domain("localhost", port: port, starttls: :postgres, timeout: 1_000)
  end

  # What an HTTP router answers with, which is exactly what a TCP route pointed at the
  # wrong entrypoint would produce.
  test "an HTTP response is reported as not-Postgres" do
    port = listener("H")

    assert {:error, {:handshake_failed, :not_postgres}} =
             TlsProbe.inspect_domain("localhost", port: port, starttls: :postgres, timeout: 1_000)
  end

  # Accepts one connection, reads the SSLRequest, writes `reply` (if any) and closes its
  # end, so every read the probe makes after that sees the reply and then `:closed`.
  defp closing_listener(reply) do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(socket)

    spawn_link(fn ->
      {:ok, conn} = :gen_tcp.accept(socket)
      {:ok, _received} = :gen_tcp.recv(conn, 8, 1_000)
      if reply, do: :gen_tcp.send(conn, reply)
      :gen_tcp.close(conn)
    end)

    port
  end

  # The TCP sockets the calling process owns. `:gen_tcp` hands a socket's port to the
  # process that opened it, so a probe that leaves its plain socket open leaves it here.
  defp owned_tcp_ports do
    for port <- Port.list(),
        Port.info(port, :connected) == {:connected, self()},
        Port.info(port, :name) == {:name, ~c"tcp_inet"},
        do: port
  end

  # The probe runs inside long-lived callers (the Domains page's re-check, the
  # certificate checks), so a socket left open on any outcome is a port leaked per probe.
  describe "the plain socket is closed whatever the server answers" do
    for {name, reply, expected} <- [
          {"a refusal", "N", :starttls_refused},
          {"a non-Postgres answer", "H", :not_postgres}
        ] do
      test "after #{name}" do
        port = listener(unquote(reply))
        before = owned_tcp_ports()

        assert {:error, {:handshake_failed, unquote(expected)}} =
                 TlsProbe.inspect_domain("localhost",
                   port: port,
                   starttls: :postgres,
                   timeout: 1_000
                 )

        assert owned_tcp_ports() -- before == []
      end
    end

    test "after the server hangs up without answering" do
      port = closing_listener(nil)
      before = owned_tcp_ports()

      assert {:error, {:handshake_failed, :closed}} =
               TlsProbe.inspect_domain("localhost",
                 port: port,
                 starttls: :postgres,
                 timeout: 1_000
               )

      assert owned_tcp_ports() -- before == []
    end

    test "after the server agrees to TLS and then hangs up" do
      port = closing_listener("S")
      before = owned_tcp_ports()

      assert {:error, {:handshake_failed, _reason}} =
               TlsProbe.inspect_domain("localhost",
                 port: port,
                 starttls: :postgres,
                 timeout: 1_000
               )

      assert owned_tcp_ports() -- before == []
    end
  end

  test "nothing listening is a connection error, not a crash" do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    assert {:error, {:handshake_failed, _reason}} =
             TlsProbe.inspect_domain("localhost", port: port, starttls: :postgres, timeout: 1_000)
  end
end
