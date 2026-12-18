defmodule HomelabWeb.SettingsRegistryAuthTest do
  # Settings saves that reported something the host was not doing: registry credentials
  # the running registry never got, a registry that did not stop, an OIDC check that
  # passed with nothing to check or for an issuer sign-in cannot use, storage roots that
  # replaced their environment variables, and a base domain that was not a hostname.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Deployments.AdoptionPolicy
  alias Homelab.Deployments.PermanentHome
  alias Homelab.Settings

  setup :set_mox_global
  setup :verify_on_exit!

  @touched ~w(instance_name base_domain wildcard_domains oidc_issuer oidc_client_id
    registry_enabled registry_username registry_password registry_host_ip
    registry_mirror_enabled adoption_root managed_root)

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    on_exit(fn -> Enum.each(@touched, &Settings.evict/1) end)

    :ok
  end

  describe "registry credentials while the registry is enabled" do
    setup do
      use_docker_mock()
      Settings.set("registry_enabled", "true")
      Settings.set("registry_username", "alice")
      Settings.set("registry_password", "old-pass", encrypt: true)

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, %{"State" => %{"Running" => true}}}
      end)

      :ok
    end

    test "a new password re-provisions the registry with it", %{conn: conn} do
      provision_succeeds()

      view = open(conn, "registry")

      view
      |> form("#settings-form", %{"registry" => %{"password" => "new-pass"}})
      |> render_submit()

      assert_received {:htpasswd, ["htpasswd", "-Bbn", "alice", "new-pass"]}
      assert_received {:docker, :post, "/containers/create?name=homelab-registry"}
      assert_received {:upload, "reg-1", "/auth"}
      assert_received {:docker, :post, "/containers/reg-1/start"}
      assert Settings.get("registry_password") == "new-pass"
      assert has_element?(view, "#flash-info", "Registry settings saved.")
    end

    test "a new username re-provisions the registry with it", %{conn: conn} do
      provision_succeeds()

      view = open(conn, "registry")
      view |> form("#settings-form", %{"registry" => %{"username" => "bob"}}) |> render_submit()

      assert_received {:htpasswd, ["htpasswd", "-Bbn", "bob", "old-pass"]}
      assert_received {:docker, :post, "/containers/reg-1/start"}
      assert Settings.get("registry_username") == "bob"
    end

    test "a registry that cannot be re-provisioned keeps the old credentials and says so",
         %{conn: conn} do
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
      stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :post, fn _path, _body, _opts ->
        {:error, {:http_error, 500, "no space left on device"}}
      end)

      view = open(conn, "registry")

      view
      |> form("#settings-form", %{"registry" => %{"password" => "new-pass"}})
      |> render_submit()

      assert has_element?(view, "#flash-error", "no space left on device")
      assert Settings.get("registry_password") == "old-pass"
      assert has_element?(view, "#settings-savebar", "Password")
    end

    test "saving without a credential change leaves the registry alone", %{conn: conn} do
      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        flunk("the registry should not be touched, got POST #{path}")
      end)

      view = open(conn, "registry")

      view
      |> form("#settings-form", %{"registry" => %{"username" => "alice", "host_ip" => "10.0.0.9"}})
      |> render_submit()

      assert Settings.get("registry_host_ip") == "10.0.0.9"
    end

    test "with the registry disabled, credentials are only saved", %{conn: conn} do
      Settings.set("registry_enabled", "false")

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        flunk("the registry should not be touched, got POST #{path}")
      end)

      view = open(conn, "registry")

      view
      |> form("#settings-form", %{"registry" => %{"password" => "new-pass"}})
      |> render_submit()

      assert Settings.get("registry_password") == "new-pass"
    end
  end

  describe "disabling the registry" do
    setup do
      use_docker_mock()
      Settings.set("registry_enabled", "true")

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
        {:ok, %{"State" => %{"Running" => true}}}
      end)

      :ok
    end

    test "a registry that will not stop is reported and stays enabled", %{conn: conn} do
      stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts ->
        {:error, {:connection_error, :econnrefused}}
      end)

      view = open(conn, "registry")
      view |> element("#registry-disable") |> render_click()

      assert has_element?(view, "#flash-error", "econnrefused")
      refute has_element?(view, "#flash-info", "Registry stopped")
      assert Settings.get("registry_enabled") == "true"
    end

    test "stopping it removes both containers and disables it", %{conn: conn} do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        send(test_pid, {:docker, :delete, path})
        {:ok, %{}}
      end)

      view = open(conn, "registry")
      view |> element("#registry-disable") |> render_click()

      assert_received {:docker, :delete, "/containers/homelab-registry?force=true"}
      assert_received {:docker, :delete, "/containers/homelab-registry-proxy?force=true"}
      assert has_element?(view, "#flash-info", "Registry stopped")
      assert Settings.get("registry_enabled") == "false"
    end

    test "containers that are already gone count as stopped", %{conn: conn} do
      stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts ->
        {:error, {:not_found, %{"message" => "No such container"}}}
      end)

      view = open(conn, "registry")
      view |> element("#registry-disable") |> render_click()

      assert has_element?(view, "#flash-info", "Registry stopped")
      assert Settings.get("registry_enabled") == "false"
    end
  end

  describe "OIDC Test discovery" do
    test "with no issuer, it fails instead of reporting success", %{conn: conn} do
      Settings.delete("oidc_issuer")
      view = open(conn, "authentication")

      view |> element("#test-oidc-discovery") |> render_click()

      assert has_element?(view, "#setting-oidc-test #oidc-check-result.hl-ink-error")
      refute has_element?(view, "#oidc-check-result.hl-ink-success")
    end

    test "an issuer that cannot do the code flow fails, naming the field", %{conn: conn} do
      issuer = serve_discovery(%{"response_types_supported" => ["id_token"]})
      Settings.set("oidc_issuer", issuer)
      view = open(conn, "authentication")

      view |> element("#test-oidc-discovery") |> render_click()

      assert has_element?(
               view,
               "#setting-oidc-test #oidc-check-result.hl-ink-error",
               "response_types_supported"
             )
    end

    test "an issuer that can do the code flow passes", %{conn: conn} do
      issuer = serve_discovery(%{"response_types_supported" => ["code"]})
      Settings.set("oidc_issuer", issuer)
      view = open(conn, "authentication")

      view |> element("#test-oidc-discovery") |> render_click()

      assert has_element?(view, "#setting-oidc-test #oidc-check-result.hl-ink-success")
    end

    test "saving an issuer that cannot do the code flow is refused", %{conn: conn} do
      Settings.delete("oidc_issuer")
      issuer = serve_discovery(%{"grant_types_supported" => ["client_credentials"]})
      view = open(conn, "authentication")

      view
      |> form("#settings-form", %{"oidc" => %{"issuer" => issuer, "client_id" => "homelab"}})
      |> render_submit()

      assert Settings.get("oidc_issuer") == nil
      assert has_element?(view, "#flash-error", "Not saved")

      assert has_element?(
               view,
               "#setting-oidc-test #oidc-check-result.hl-ink-error",
               "grant_types_supported"
             )
    end
  end

  describe "storage roots" do
    setup do
      prev = {
        Application.get_env(:homelab, :adoption_root),
        Application.get_env(:homelab, :managed_root)
      }

      Application.put_env(:homelab, :adoption_root, "/srv/env-adoption")
      Application.put_env(:homelab, :managed_root, "/srv/env-managed")

      on_exit(fn ->
        {adoption, managed} = prev
        restore_app_env(:adoption_root, adoption)
        restore_app_env(:managed_root, managed)
      end)

      :ok
    end

    test "a saved root wins without replacing HOMELAB_*_ROOT", %{conn: conn} do
      view = open(conn, "infrastructure")

      view
      |> form("#settings-form", %{
        "storage" => %{"adoption_root" => "/srv/ui-adoption", "managed_root" => "/srv/ui-managed"}
      })
      |> render_submit()

      assert AdoptionPolicy.fetch_adoption_root() == {:ok, "/srv/ui-adoption"}
      assert PermanentHome.fetch_managed_root() == {:ok, "/srv/ui-managed"}

      Settings.delete("adoption_root")
      Settings.delete("managed_root")

      assert AdoptionPolicy.fetch_adoption_root() == {:ok, "/srv/env-adoption"}
      assert PermanentHome.fetch_managed_root() == {:ok, "/srv/env-managed"}
    end
  end

  describe "base domain in General" do
    setup do
      Settings.set("base_domain", "before.example.test")
      :ok
    end

    for value <- ["/", "https://", " ", "lab"] do
      test "#{inspect(value)} is refused with an error on the field", %{conn: conn} do
        view = open(conn, "general")

        view
        |> form("#settings-form", %{"general" => %{"base_domain" => unquote(value)}})
        |> render_submit()

        assert Settings.get("base_domain") == "before.example.test"
        assert has_element?(view, "#setting-base-domain #general-base-domain-error")
        assert has_element?(view, "#general-base-domain[aria-invalid=true]")
        assert has_element?(view, "#settings-savebar", "Base domain")
      end
    end

    test "a pasted URL is saved as its hostname", %{conn: conn} do
      view = open(conn, "general")

      view
      |> form("#settings-form", %{"general" => %{"base_domain" => "https://Lab.Example.com/"}})
      |> render_submit()

      assert Settings.get("base_domain") == "lab.example.com"
      assert Homelab.Config.base_domain() == "lab.example.com"
      refute has_element?(view, "#general-base-domain-error")
      refute has_element?(view, "#settings-savebar")
    end
  end

  # The LiveView runs in its own process, so the mock goes in the app env rather than the
  # process dictionary.
  defp use_docker_mock do
    prev = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    on_exit(fn -> restore_app_env(:docker_client, prev) end)
  end

  # Every Docker call `Registry.ensure_registry/1` makes, answered as a working daemon.
  defp provision_succeeds do
    test_pid = self()
    line = "user:$2y$05$abcdefghijklmnopqrstuv"
    framed = <<1, 0, 0, 0, byte_size(line)::32>> <> line

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{
           "Id" => "traefik-1",
           "NetworkSettings" => %{"Networks" => %{"homelab-iab-internal" => %{}}}
         }}

      # No replace was left unfinished.
      "/containers/homelab-registry-previous/json", _opts ->
        {:error, {:not_found, %{}}}

      path, _opts ->
        if path =~ "/logs?stdout=true", do: {:ok, framed}, else: {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)

    stub(Homelab.Mocks.DockerClient, :upload_archive, fn container, path, _tar ->
      send(test_pid, {:upload, container, path})
      :ok
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      send(test_pid, {:docker, :post, path})

      cond do
        path == "/containers/create" ->
          send(test_pid, {:htpasswd, body["Cmd"]})
          {:ok, %{"Id" => "htp-1"}}

        path == "/containers/create?name=homelab-registry" ->
          {:ok, %{"Id" => "reg-1"}}

        String.ends_with?(path, "/wait") ->
          {:ok, %{"StatusCode" => 0}}

        true ->
          {:ok, %{}}
      end
    end)
  end

  defp serve_discovery(fields) do
    bypass = Bypass.open()
    issuer = "http://localhost:#{bypass.port}"

    Bypass.stub(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(
          Map.merge(
            %{
              "issuer" => issuer,
              "authorization_endpoint" => "#{issuer}/authorize",
              "token_endpoint" => "#{issuer}/token",
              "userinfo_endpoint" => "#{issuer}/userinfo",
              "jwks_uri" => "#{issuer}/jwks.json"
            },
            fields
          )
        )
      )
    end)

    issuer
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:homelab, key)
  defp restore_app_env(key, value), do: Application.put_env(:homelab, key, value)

  defp open(conn, section) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=#{section}")
    view
  end
end
