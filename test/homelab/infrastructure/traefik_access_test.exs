defmodule Homelab.Infrastructure.TraefikAccessTest do
  use Homelab.DataCase, async: true

  import Mox

  alias Homelab.Infrastructure.TraefikAccess

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    traefik(running: true, address: "127.0.0.1")
    :ok
  end

  defp traefik(running: running?, address: address) do
    stub(Homelab.Mocks.DockerClient, :get, fn "/containers/homelab-traefik/json", _opts ->
      {:ok,
       %{
         "Id" => "traefik",
         "State" => %{"Running" => running?},
         "NetworkSettings" => %{
           "Networks" => %{"homelab-iab-internal" => %{"IPAddress" => address}}
         }
       }}
    end)
  end

  defp api(path, status, body) do
    bypass = Bypass.open()

    Bypass.expect_once(bypass, "GET", path, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(status, Jason.encode!(body))
    end)

    [port: bypass.port]
  end

  describe "backends/3" do
    test "reads the hosts of an HTTP service" do
      servers = [%{"url" => "http://10.9.0.4:3000"}, %{"url" => "http://10.9.0.5:3000"}]

      opts =
        api("/api/http/services/app-example-com@docker", 200, %{
          loadBalancer: %{servers: servers}
        })

      assert TraefikAccess.backends(:http, "app-example-com", opts) ==
               {:ok, ["10.9.0.4", "10.9.0.5"]}
    end

    test "reads the hosts of a TCP service" do
      opts =
        api("/api/tcp/services/db-example-com-5432@docker", 200, %{
          loadBalancer: %{servers: [%{"address" => "10.9.0.6:5432"}]}
        })

      assert TraefikAccess.backends(:tcp, "db-example-com-5432", opts) == {:ok, ["10.9.0.6"]}
    end

    test "says when Traefik has no such route" do
      opts = api("/api/http/services/app@docker", 404, %{message: "service not found"})
      assert TraefikAccess.backends(:http, "app", opts) == {:error, :no_route}
    end
  end

  describe "router?/3" do
    for {status, body, served?} <- [
          {200, %{status: "enabled"}, true},
          {200, %{status: "disabled", error: ["middleware does not exist"]}, false},
          {404, %{message: "router not found"}, false}
        ] do
      test "is #{served?} for #{status} #{inspect(body)}" do
        opts = api("/api/http/routers/app@docker", unquote(status), unquote(Macro.escape(body)))
        assert TraefikAccess.router?(:http, "app", opts) == {:ok, unquote(served?)}
      end
    end

    test "is unknown when the API fails" do
      opts = api("/api/http/routers/app@docker", 503, %{})
      assert TraefikAccess.router?(:http, "app", opts) == {:error, {:traefik_api, 503}}
    end
  end

  describe "ready/1" do
    test "asks the API" do
      assert TraefikAccess.ready(api("/api/version", 200, %{Version: "3.6"})) == :ok

      assert TraefikAccess.ready(api("/api/version", 503, %{})) ==
               {:error, {:traefik_api, 503}}
    end

    test "says when Traefik is stopped" do
      traefik(running: false, address: "")
      assert TraefikAccess.ready() == {:error, :traefik_not_running}
    end
  end

  # A server that completes one TLS handshake, reports the name the client asked for, and
  # then does what `serve` says with the connection.
  defp tls_server(serve) do
    test = self()
    config = certificate()

    {:ok, listener} =
      :ssl.listen(
        0,
        [
          active: false,
          ip: {127, 0, 0, 1},
          alpn_preferred_protocols: ["postgresql", "http/1.1"],
          sni_fun: fn name ->
            send(test, {:asked_for, to_string(name)})
            config
          end
        ] ++ config
      )

    {:ok, {_address, port}} = :ssl.sockname(listener)

    spawn_link(fn ->
      {:ok, transport} = :ssl.transport_accept(listener)
      {:ok, socket} = :ssl.handshake(transport)
      serve.(socket)
    end)

    [port: port]
  end

  defp certificate do
    options = [key: {:namedCurve, :secp256r1}, digest: :sha256]

    %{root: options, peer: options}
    |> :public_key.pkix_test_data()
    |> Keyword.take([:cert, :key])
  end

  describe "hold_open/2" do
    test "a connection the backend keeps waiting on is a route that works" do
      opts = tls_server(fn socket -> :ssl.recv(socket, 0) end)

      assert TraefikAccess.hold_open("db.example.com", opts) == :ok
      assert_received {:asked_for, "db.example.com"}
    end

    test "a connection closed after the handshake is a backend Traefik cannot reach" do
      opts = tls_server(fn socket -> :ssl.close(socket) end)

      assert {:error, {:connection_dropped, :closed}} =
               TraefikAccess.hold_open("db.example.com", opts)
    end
  end

  test "reach/2 asks Traefik's address for the app's name" do
    test = self()

    opts =
      tls_server(fn socket ->
        {:ok, request} = :ssl.recv(socket, 0, 1_000)
        send(test, {:request, to_string(request)})
        :ssl.send(socket, "HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\n\r\n")
        :ssl.recv(socket, 0)
      end)

    assert {:ok, %{status: 401, served_by: :app}} = TraefikAccess.reach("app.example.com", opts)
    assert_received {:asked_for, "app.example.com"}
    assert_received {:request, request}
    assert request =~ ~r/^host: app\.example\.com/im
  end
end
