defmodule HomelabWeb.SettingsBugfixTest do
  # Settings bugs where what the page showed, counted as a change, or saved was not what
  # the app does: the base domain, the DNS switches, the OIDC check, the Cloudflare clear,
  # blanked fields, and the registry mirror.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Config
  alias Homelab.Settings

  setup :set_mox_global
  setup :verify_on_exit!

  @touched ~w(instance_name base_domain wildcard_domains oidc_issuer oidc_client_id
    registrar public_dns_provider internal_dns_provider cloudflare_api_token
    namecheap_use_sandbox unifi_skip_tls_verify ghcr_username registry_enabled
    registry_username registry_password registry_host_ip registry_mirror_enabled
    adoption_root managed_root)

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

    on_exit(fn ->
      Enum.each(@touched, &Settings.evict/1)
      Application.delete_env(:homelab, :adoption_root)
      Application.delete_env(:homelab, :managed_root)
    end)

    :ok
  end

  describe "base domain" do
    test "the saved setting is the domain the app uses" do
      Settings.set("base_domain", "saved.example.test")

      assert Config.base_domain() == "saved.example.test"
      assert Config.registry_ref_prefix() == "registry.saved.example.test"
    end

    test "a saved base domain wins over HOMELAB_BASE_DOMAIN" do
      put_env_base_domain("env.example.test")
      Settings.set("base_domain", "saved.example.test")

      assert Config.base_domain() == "saved.example.test"
    end

    test "with nothing saved, HOMELAB_BASE_DOMAIN is used" do
      put_env_base_domain("env.example.test")

      assert Config.base_domain() == "env.example.test"
    end

    test "with neither, there is no base domain" do
      put_env_base_domain(nil)

      assert Config.fetch_base_domain() == {:error, :base_domain_unconfigured}
      assert_raise ArgumentError, ~r/HOMELAB_BASE_DOMAIN/, fn -> Config.base_domain() end
    end

    test "clearing the saved one falls back to HOMELAB_BASE_DOMAIN" do
      put_env_base_domain("env.example.test")
      Settings.set("base_domain", "saved.example.test")
      Settings.delete("base_domain")

      assert Config.base_domain() == "env.example.test"
    end

    test "saving it in General changes the domain in the page header", %{conn: conn} do
      Settings.set("base_domain", "before.example.test")
      view = open(conn, "general")
      assert has_element?(view, "#settings-header .hl-mono", "before.example.test")

      view
      |> form("#settings-form", general: %{"base_domain" => "after.example.test"})
      |> render_submit()

      assert has_element?(view, "#settings-header .hl-mono", "after.example.test")
      assert Config.base_domain() == "after.example.test"
    end
  end

  describe "UniFi skip TLS verification" do
    test "is saved when UniFi is the internal provider", %{conn: conn} do
      Settings.set("internal_dns_provider", "unifi")
      view = open(conn, "dns")

      edit(view, "dns", "unifi_skip_tls_verify", "true")
      assert has_element?(view, "#settings-savebar", "Skip TLS verification")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("unifi_skip_tls_verify") == "true"
      refute has_element?(view, "#settings-savebar")
      assert has_element?(view, "#dns-unifi-skip-tls-verify[checked]")
    end

    test "switching it off is saved as false", %{conn: conn} do
      Settings.set("internal_dns_provider", "unifi")
      Settings.set("unifi_skip_tls_verify", "true")
      view = open(conn, "dns")
      assert has_element?(view, "#dns-unifi-skip-tls-verify[checked]")

      edit(view, "dns", "unifi_skip_tls_verify", "false")
      assert has_element?(view, "#settings-savebar", "Skip TLS verification")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("unifi_skip_tls_verify") == "false"
    end
  end

  describe "Namecheap sandbox" do
    test "choosing Namecheap shows the stored state and is not a change of its own",
         %{conn: conn} do
      Settings.set("namecheap_use_sandbox", "true")
      view = open(conn, "dns")
      refute has_element?(view, "#dns-namecheap-use-sandbox")

      edit(view, "dns", "registrar", "namecheap")

      assert has_element?(view, "#dns-namecheap-use-sandbox[checked]")
      assert has_element?(view, "#settings-savebar", "1 unsaved change")
      refute has_element?(view, "#settings-savebar", "Use sandbox API")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("registrar") == "namecheap"
      assert Settings.get("namecheap_use_sandbox") == "true"
    end

    test "switching it off once it is on screen is saved as false", %{conn: conn} do
      Settings.set("registrar", "namecheap")
      Settings.set("namecheap_use_sandbox", "true")
      view = open(conn, "dns")

      edit(view, "dns", "namecheap_use_sandbox", "false")
      assert has_element?(view, "#settings-savebar", "Use sandbox API")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("namecheap_use_sandbox") == "false"
    end
  end

  describe "OIDC Test discovery" do
    test "checks the issuer typed into the form, not the saved one", %{conn: conn} do
      down = Bypass.open()
      Bypass.down(down)
      Settings.set("oidc_issuer", "http://localhost:#{down.port}")

      up = Bypass.open()
      issuer = "http://localhost:#{up.port}"
      expect_discovery(up, issuer)

      view = open(conn, "authentication")
      edit(view, "oidc", "issuer", issuer)

      view |> element("#test-oidc-discovery") |> render_click()

      assert has_element?(view, "#setting-oidc-test #oidc-check-result.hl-ink-success")
      assert Settings.get("oidc_issuer") == "http://localhost:#{down.port}"
    end
  end

  describe "Cloudflare token clear" do
    test "is offered when the token is used only for public DNS", %{conn: conn} do
      Settings.set("public_dns_provider", "cloudflare")
      Settings.set("cloudflare_api_token", "tok-public", encrypt: true)
      view = open(conn, "dns")

      assert has_element?(view, "#dns-danger #clear-cloudflare-api-token[data-confirm]")

      view |> element("#clear-cloudflare-api-token") |> render_click()

      assert Settings.get("cloudflare_api_token") == nil
      refute has_element?(view, "#clear-cloudflare-api-token")
    end

    test "is offered for a stored token no provider uses", %{conn: conn} do
      Settings.set("cloudflare_api_token", "tok-orphan", encrypt: true)
      view = open(conn, "dns")

      assert has_element?(view, "#dns-danger #clear-cloudflare-api-token")
    end
  end

  # Each field either saves its empty value or never counts a blank as a change.
  describe "clearing a field" do
    test "the GitHub username is removed, so pulls fall back to the default", %{conn: conn} do
      Settings.set("ghcr_username", "octocat")
      view = open(conn, "registries")

      edit(view, "registry", "ghcr_username", "")
      assert has_element?(view, "#settings-savebar", "GitHub username")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("ghcr_username") == nil
      refute has_element?(view, "#settings-savebar")
      assert has_element?(view, "#registry-ghcr-username[value='']")
    end

    test "the registry host IP is removed", %{conn: conn} do
      Settings.set("registry_host_ip", "203.0.113.9")
      view = open(conn, "registry")

      edit(view, "registry", "host_ip", "")
      assert has_element?(view, "#settings-savebar", "Host IP")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("registry_host_ip") == nil
      refute has_element?(view, "#settings-savebar")
    end

    test "the registry username is required, so a blank is not a change", %{conn: conn} do
      Settings.set("registry_username", "bob")
      view = open(conn, "registry")

      edit(view, "registry", "username", "")

      refute has_element?(view, "#settings-savebar")
      assert Settings.get("registry_username") == "bob"
    end

    test "a storage root cannot be blanked, so a blank is not a change", %{conn: conn} do
      Settings.set("adoption_root", "/srv/appdata", category: "infrastructure")
      Settings.set("managed_root", "/mnt/tank/managed", category: "infrastructure")
      view = open(conn, "infrastructure")

      edit(view, "storage", "adoption_root", "")
      refute has_element?(view, "#settings-savebar")

      edit(view, "storage", "managed_root", "  ")
      refute has_element?(view, "#settings-savebar")
    end
  end

  describe "registry mirror while the registry is running" do
    setup do
      prev_client = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

      on_exit(fn ->
        if prev_client,
          do: Application.put_env(:homelab, :docker_client, prev_client),
          else: Application.delete_env(:homelab, :docker_client)
      end)

      Settings.set("registry_enabled", "true")
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

        path, _opts ->
          send(test_pid, {:docker, :get, path})
          {:error, {:not_found, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        send(test_pid, {:docker, :delete, path})
        {:ok, %{}}
      end)

      :ok
    end

    test "turning it on starts the mirror", %{conn: conn} do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        send(test_pid, {:docker, :post, path})

        if String.starts_with?(path, "/containers/create"),
          do: {:ok, %{"Id" => "proxy-1"}},
          else: {:ok, %{}}
      end)

      view = open(conn, "registry")
      edit(view, "registry", "mirror_enabled", "true")
      view |> form("#settings-form") |> render_submit()

      assert_received {:docker, :post, "/containers/create?name=homelab-registry-proxy"}
      assert_received {:docker, :post, "/containers/proxy-1/start"}
      assert Settings.get("registry_mirror_enabled") == "true"
      assert has_element?(view, "#flash-info", "Registry settings saved.")
    end

    test "a mirror that will not start is reported and not saved", %{conn: conn} do
      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        if String.starts_with?(path, "/containers/create"),
          do: {:error, {:http_error, 500, "no space left"}},
          else: {:ok, %{}}
      end)

      view = open(conn, "registry")
      edit(view, "registry", "mirror_enabled", "true")
      view |> form("#settings-form") |> render_submit()

      assert has_element?(view, "#flash-error", "The mirror could not be started")
      assert Settings.get("registry_mirror_enabled") in [nil, "false"]
      assert has_element?(view, "#settings-savebar", "Run the docker.io pull-through mirror")
    end

    test "turning it off removes the mirror", %{conn: conn} do
      Settings.set("registry_mirror_enabled", "true")
      stub(Homelab.Mocks.DockerClient, :post, fn _path, _body, _opts -> {:ok, %{}} end)

      view = open(conn, "registry")
      edit(view, "registry", "mirror_enabled", "false")
      view |> form("#settings-form") |> render_submit()

      assert_received {:docker, :delete, "/containers/homelab-registry-proxy?force=true"}
      refute_received {:docker, :delete, "/containers/homelab-registry?force=true"}
      assert Settings.get("registry_mirror_enabled") == "false"
    end

    test "with the registry disabled, the switch only saves the setting", %{conn: conn} do
      Settings.set("registry_enabled", "false")

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        flunk("no container should be touched, got POST #{path}")
      end)

      view = open(conn, "registry")
      edit(view, "registry", "mirror_enabled", "true")
      view |> form("#settings-form") |> render_submit()

      assert Settings.get("registry_mirror_enabled") == "true"
    end
  end

  describe "registry state pill" do
    setup do
      prev_client = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

      on_exit(fn ->
        if prev_client,
          do: Application.put_env(:homelab, :docker_client, prev_client),
          else: Application.delete_env(:homelab, :docker_client)
      end)

      :ok
    end

    test "shows Running when the container runs, even with the setting off", %{conn: conn} do
      inspect_registry({:ok, %{"State" => %{"Running" => true, "Status" => "running"}}})
      view = open(conn, "registry")

      assert has_element?(view, "#registry-state.hl-success", "Running")
      refute has_element?(view, "#registry-state-error")
    end

    test "shows Stopped for a container that exists but is not running", %{conn: conn} do
      Settings.set("registry_enabled", "true")
      inspect_registry({:ok, %{"State" => %{"Running" => false, "Status" => "exited"}}})
      view = open(conn, "registry")

      assert has_element?(view, "#registry-state.hl-warning", "Stopped")
      refute has_element?(view, "#registry-state", "Running")
    end

    test "shows Not running when there is no container, even with the setting on",
         %{conn: conn} do
      Settings.set("registry_enabled", "true")
      inspect_registry({:error, {:not_found, %{"message" => "No such container"}}})
      view = open(conn, "registry")

      assert has_element?(view, "#registry-state.hl-warning", "Not running")
      refute has_element?(view, "#registry-state", "Running")
      assert has_element?(view, "#registry-danger #registry-disable")
    end

    test "with the setting off and no container, Not running is neutral", %{conn: conn} do
      inspect_registry({:error, {:not_found, %{}}})
      view = open(conn, "registry")

      assert has_element?(view, "#registry-state", "Not running")
      refute has_element?(view, "#registry-state.hl-warning")
      assert has_element?(view, "#registry-enable")
    end

    test "says the state is unknown, and why, when Docker cannot be asked", %{conn: conn} do
      Settings.set("registry_enabled", "true")
      inspect_registry({:error, {:connection_error, :econnrefused}})
      view = open(conn, "registry")

      assert has_element?(view, "#registry-state.hl-warning", "State unknown")
      assert has_element?(view, "#registry-status #registry-state-error", "econnrefused")
      refute has_element?(view, "#registry-state", "Running")
    end
  end

  # HOMELAB_BASE_DOMAIN as config/runtime.exs stores it; `nil` for unset.
  defp put_env_base_domain(domain) do
    prev = Application.get_env(:homelab, :env_base_domain)

    if domain,
      do: Application.put_env(:homelab, :env_base_domain, domain),
      else: Application.delete_env(:homelab, :env_base_domain)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:homelab, :env_base_domain, prev),
        else: Application.delete_env(:homelab, :env_base_domain)
    end)
  end

  defp inspect_registry(result) do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/containers/homelab-registry/json", _opts -> result
      _path, _opts -> {:error, {:not_found, %{}}}
    end)
  end

  defp open(conn, section) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=#{section}")
    view
  end

  defp edit(view, ns, key, value) do
    view
    |> form("#settings-form", %{ns => %{key => value}})
    |> render_change()
  end

  defp expect_discovery(bypass, issuer) do
    Bypass.expect(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "issuer" => issuer,
          "authorization_endpoint" => "#{issuer}/authorize",
          "token_endpoint" => "#{issuer}/token",
          "userinfo_endpoint" => "#{issuer}/userinfo",
          "jwks_uri" => "#{issuer}/jwks.json",
          "response_types_supported" => ["code"]
        })
      )
    end)
  end
end
