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

  describe "router?/2" do
    # An API that has `routers` by name, each `{status, body}`, and 404s for any other.
    defp routers(routers) do
      bypass = Bypass.open()

      Bypass.stub(bypass, "GET", "/api/http/routers/:name", fn conn ->
        name = conn.path_info |> List.last() |> String.trim_trailing("@docker")
        {status, body} = Map.get(routers, name, {404, %{message: "router not found"}})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(status, Jason.encode!(body))
      end)

      [port: bypass.port]
    end

    defp router(status, entry_points), do: {200, %{status: status, entryPoints: entry_points}}

    test "asks for the router of both entry points when Traefik has not split it" do
      for {status, served?} <- [{"enabled", true}, {"warning", true}, {"disabled", false}] do
        opts = routers(%{"app" => router(status, ["web", "websecure"])})
        assert TraefikAccess.router?("app", opts) == {:ok, served?}
      end
    end

    # What Traefik has when its HTTPS entry point has a middleware.
    test "asks for the HTTPS half when Traefik has split it" do
      for {status, served?} <- [{"enabled", true}, {"disabled", false}] do
        opts =
          routers(%{
            "app" => router("enabled", ["web"]),
            "websecure-app" => router(status, ["websecure"])
          })

        assert TraefikAccess.router?("app", opts) == {:ok, served?}
      end
    end

    test "is no for one that does not serve HTTPS, and for one Traefik does not have" do
      assert TraefikAccess.router?("app", routers(%{"app" => router("enabled", ["web"])})) ==
               {:ok, false}

      assert TraefikAccess.router?("app", routers(%{})) == {:ok, false}
    end

    test "is unknown when the API fails" do
      for name <- ["app", "websecure-app"] do
        opts = routers(%{name => {503, %{}}})
        assert TraefikAccess.router?("app", opts) == {:error, {:traefik_api, 503}}
      end
    end
  end

  # The name of a file's router ends in `@file`, and the search finds a container's too when
  # its name has the same in it.
  test "closed_rules/1 reads the rules of HIAB's routers of closed routes" do
    test = self()

    get = fn path ->
      send(test, {:asked, path})

      {:ok,
       [
         %{"name" => "hiab-closed-0@file", "provider" => "file", "rule" => "Host(`a.test`)"},
         %{"name" => "hiab-closed@docker", "provider" => "docker", "rule" => "Host(`b.test`)"}
       ]}
    end

    assert TraefikAccess.closed_rules(get: get) == {:ok, ["Host(`a.test`)"]}
    assert_received {:asked, "/api/http/routers?search=hiab-closed&per_page=10000"}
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
