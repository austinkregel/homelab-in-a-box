defmodule HomelabWeb.SettingsInstanceTest do
  # The General, Authentication and DNS & Domains sections of Settings, built from the
  # design system's settings groups and rows.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Settings
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  @touched ~w(instance_name base_domain wildcard_domains tls_enforced oidc_issuer oidc_client_id
    oidc_client_secret forward_auth_address registrar public_dns_provider internal_dns_provider
    cloudflare_api_token acme_dns_api_token namecheap_use_sandbox unifi_skip_tls_verify)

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

    Settings.set("instance_name", "Test Lab")
    Settings.set("base_domain", "lab.test.local")

    on_exit(fn ->
      Enum.each(
        [Homelab.Networking.publish_address_setting() | @touched],
        &Settings.evict/1
      )
    end)

    :ok
  end

  describe "General" do
    test "renders the board's groups in order, with the instance fields in the settings form",
         %{conn: conn} do
      view = open(conn, "general")

      assert group_titles(view, "#general-section") == [
               "Instance",
               "HTTPS",
               "Configuration",
               "Danger"
             ]

      for field <- ~w(instance_name base_domain wildcard_domains) do
        assert has_element?(
                 view,
                 "#settings-form #settings-instance input[name='general[#{field}]']"
               )
      end

      assert has_element?(view, "#settings-danger.hl-group-danger")
      assert_clean(view, "#general-section")
    end

    test "the wildcard help names the base domain's own wildcard", %{conn: conn} do
      view = open(conn, "general")

      assert has_element?(view, "#setting-wildcard-domains .hl-setting-help", "*.lab.test.local")
    end

    test "while HTTPS is enforced, the switch is on and turning it off clears enforcement",
         %{conn: conn} do
      Settings.set(Homelab.Infrastructure.tls_enforced_setting(), "true")
      view = open(conn, "general")

      assert has_element?(
               view,
               "#settings-https #disable-tls-enforcement[role='switch'][aria-checked='true'][phx-click='disable_tls_enforcement'][data-confirm]"
             )

      refute has_element?(view, "#tls-enforcement-off")
      assert_clean(view, "#general-section")

      view |> element("#disable-tls-enforcement") |> render_click()

      refute Homelab.Infrastructure.tls_enforced?()
      refute has_element?(view, "#disable-tls-enforcement")
      assert has_element?(view, "#tls-enforcement-off[aria-checked='false'][disabled]")
    end

    test "while HTTPS is not enforced, the switch shows off and offers no action",
         %{conn: conn} do
      view = open(conn, "general")

      assert has_element?(
               view,
               "#settings-https #tls-enforcement-off[role='switch'][aria-checked='false'][disabled]"
             )

      refute has_element?(view, "#tls-enforcement-off[phx-click]")
      refute has_element?(view, "#disable-tls-enforcement")
      assert_clean(view, "#general-section")
    end

    test "Export downloads the config export", %{conn: conn} do
      view = open(conn, "general")

      assert has_element?(
               view,
               "#settings-configuration a#settings-export[href='/settings/export'][download]"
             )
    end

    test "Run setup again is in the Danger group, confirms, and goes to setup", %{conn: conn} do
      Settings.set("oidc_issuer", "https://auth.example.com")
      Settings.set("oidc_client_id", "homelab")
      view = open(conn, "general")

      assert has_element?(
               view,
               "#settings-danger #rerun-setup-button[phx-click='rerun_setup'][data-confirm]"
             )

      view |> element("#rerun-setup-button") |> render_click()

      assert_redirect(view, ~p"/setup")
      refute Settings.setup_completed?()
    end
  end

  describe "Authentication" do
    test "shows the sign-in warning, then the OIDC and forward-auth groups in the form",
         %{conn: conn} do
      view = open(conn, "authentication")

      assert has_element?(view, "#authentication-section #oidc-lockout-warning.hl-warning")
      assert group_titles(view, "#authentication-section") == ["OIDC provider", "Forward auth"]

      for field <- ~w(issuer client_id client_secret) do
        assert has_element?(view, "#settings-form #oidc-settings input[name='oidc[#{field}]']")
      end

      assert has_element?(
               view,
               "#settings-form #forward-auth-settings input[name='forward_auth[forward_auth_address]']"
             )

      assert_clean(view, "#authentication-section")
    end

    test "the redirect URI is the one the app sends", %{conn: conn} do
      view = open(conn, "authentication")

      assert has_element?(
               view,
               "#oidc-redirect-uri",
               HomelabWeb.Endpoint.url() <> "/auth/oidc/callback"
             )
    end

    test "a stored client secret is never rendered, only marked unchanged", %{conn: conn} do
      Settings.set("oidc_client_secret", "hunter2", category: "auth", encrypt: true)
      view = open(conn, "authentication")

      assert has_element?(
               view,
               "#oidc-client-secret[type='password'][value=''][placeholder='•••••••• (unchanged)']"
             )

      refute render(view) =~ "hunter2"
    end

    test "Test discovery shows a failed check", %{conn: conn} do
      bypass = Bypass.open()
      Bypass.down(bypass)
      Settings.set("oidc_issuer", "http://localhost:#{bypass.port}")
      view = open(conn, "authentication")

      refute has_element?(view, "#oidc-check-result")

      view |> element("#test-oidc-discovery") |> render_click()

      assert has_element?(view, "#setting-oidc-test #oidc-check-result.hl-ink-error")
      assert_clean(view, "#authentication-section")
    end

    test "Test discovery shows a passing check", %{conn: conn} do
      bypass = Bypass.open()
      issuer = "http://localhost:#{bypass.port}"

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

      Settings.set("oidc_issuer", issuer)
      view = open(conn, "authentication")

      view |> element("#test-oidc-discovery") |> render_click()

      assert has_element?(view, "#setting-oidc-test #oidc-check-result.hl-ink-success")
    end

    test "the forward-auth address is marked as the default only while it is", %{conn: conn} do
      view = open(conn, "authentication")

      assert has_element?(
               view,
               "#forward-auth-address[value='#{Homelab.Config.default_forward_auth_address()}']"
             )

      assert has_element?(view, "#setting-forward-auth-address #forward-auth-default")

      Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
      view = open(conn, "authentication")

      refute has_element?(view, "#forward-auth-default")
    end
  end

  describe "DNS & Domains" do
    test "with nothing configured, renders the board's groups and no Danger group",
         %{conn: conn} do
      view = open(conn, "dns")

      assert group_titles(view, "#dns-section") == [
               "Domain registrar",
               "Public DNS",
               "TLS certificates",
               "Internal DNS",
               "UniFi Network",
               "Record address",
               "Pi-hole (fallback)"
             ]

      for select <- ~w(registrar public_dns_provider internal_dns_provider unifi_api_version) do
        assert has_element?(view, "#settings-form select[name='dns[#{select}]']")
      end

      refute has_element?(view, "#dns-danger")
      refute has_element?(view, "#dns-cloudflare-api-token-registrar")
      refute has_element?(view, "#dns-cloudflare-api-token-public")
      assert_clean(view, "#dns-section")
    end

    test "without a DNS-01 credential, the TLS group says none is in use", %{conn: conn} do
      view = open(conn, "dns")

      assert has_element?(
               view,
               "#dns-tls .hl-group-head p",
               "*.#{Homelab.Config.base_domain()}"
             )

      assert has_element?(view, "#dns-acme-source.hl-pill.hl-warning", "None")
    end

    test "with Cloudflare as registrar and a stored token, the token row, its source and its clear show",
         %{conn: conn} do
      Settings.set("registrar", "cloudflare")
      Settings.set("public_dns_provider", "cloudflare")
      Settings.set("cloudflare_api_token", "tok-123", encrypt: true)
      view = open(conn, "dns")

      assert has_element?(
               view,
               "#settings-form #dns-registrar #dns-cloudflare-api-token-registrar[type='password']"
             )

      refute has_element?(view, "#dns-cloudflare-api-token-public")

      assert has_element?(
               view,
               "#setting-dns-public-provider .hl-setting-help",
               "Uses the Cloudflare API token above."
             )

      assert has_element?(view, "#dns-acme-source.hl-success", "Cloudflare API token")
      refute render(view) =~ "tok-123"

      assert has_element?(
               view,
               "#dns-danger.hl-group-danger #clear-cloudflare-api-token[data-confirm]"
             )

      assert_clean(view, "#dns-section")

      view |> element("#clear-cloudflare-api-token") |> render_click()

      assert Settings.get("cloudflare_api_token") == nil
      refute has_element?(view, "#clear-cloudflare-api-token")
    end

    test "Cloudflare for public DNS only asks for the token in the Public DNS group",
         %{conn: conn} do
      Settings.set("public_dns_provider", "cloudflare")
      view = open(conn, "dns")

      assert has_element?(
               view,
               "#settings-form #dns-public #dns-cloudflare-api-token-public[name='dns[cloudflare_api_token]']"
             )

      refute has_element?(view, "#dns-cloudflare-api-token-registrar")
    end

    test "choosing Namecheap shows its rows before anything is saved", %{conn: conn} do
      view = open(conn, "dns")

      refute has_element?(view, "#dns-namecheap-use-sandbox")

      view
      |> form("#settings-form", %{"dns" => %{"registrar" => "namecheap"}})
      |> render_change()

      for field <- ~w(namecheap_api_user namecheap_api_key namecheap_client_ip) do
        assert has_element?(view, "#settings-form #dns-registrar [name='dns[#{field}]']")
      end

      assert has_element?(
               view,
               "#dns-registrar input#dns-namecheap-use-sandbox[type='checkbox'][role='switch'][name='dns[namecheap_use_sandbox]'][value='true']"
             )

      assert Settings.get("registrar") == nil
      assert_clean(view, "#dns-section")
    end

    test "with Namecheap saved, the sandbox switch shows the stored state", %{conn: conn} do
      Settings.set("registrar", "namecheap")
      Settings.set("namecheap_use_sandbox", "true")
      view = open(conn, "dns")

      assert has_element?(view, "#dns-registrar #dns-namecheap-use-sandbox[checked]")
      assert_clean(view, "#dns-section")
    end

    test "the UniFi skip-TLS switch is a checkbox in the form that follows its edit",
         %{conn: conn} do
      view = open(conn, "dns")

      assert has_element?(
               view,
               "#settings-form #dns-unifi input#dns-unifi-skip-tls-verify[type='checkbox'][role='switch'][name='dns[unifi_skip_tls_verify]']"
             )

      refute has_element?(view, "#dns-unifi-skip-tls-verify[checked]")

      view
      |> form("#settings-form", %{"dns" => %{"unifi_skip_tls_verify" => "true"}})
      |> render_change()

      assert has_element?(view, "#dns-unifi-skip-tls-verify[checked]")
    end

    test "a stored ACME token is the source in use and can be cleared from Danger",
         %{conn: conn} do
      Settings.set("acme_dns_api_token", "acme-tok", encrypt: true)
      view = open(conn, "dns")

      assert has_element?(view, "#dns-acme-source.hl-success", "ACME DNS API token")
      assert has_element?(view, "#dns-danger #clear-acme-dns-api-token")
      refute has_element?(view, "#clear-cloudflare-api-token")
      assert_clean(view, "#dns-section")

      view |> element("#clear-acme-dns-api-token") |> render_click()

      assert Settings.get("acme_dns_api_token") == nil
      refute has_element?(view, "#dns-danger")
      assert has_element?(view, "#dns-acme-source.hl-warning", "None")
    end

    test "a stored record address the host no longer holds is flagged", %{conn: conn} do
      Settings.set(Homelab.Networking.publish_address_setting(), "203.0.113.250")
      view = open(conn, "dns")

      assert has_element?(
               view,
               "#setting-dns-publish-address #dns-publish-address-stale.hl-ink-warning",
               "203.0.113.250"
             )

      assert_clean(view, "#dns-section")
    end

    test "with detection in effect, the record address is not flagged", %{conn: conn} do
      view = open(conn, "dns")

      assert has_element?(view, "#dns-publish-address option[value=''][selected]")
      refute has_element?(view, "#dns-publish-address-stale")
    end
  end

  defp open(conn, section) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=#{section}")
    view
  end

  defp group_titles(view, root) do
    view
    |> element(root)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".hl-group > .hl-group-head > h2")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp assert_clean(view, root) do
    html = view |> element(root) |> render()

    assert DaisyClasses.find(html) == [],
           "daisyUI in #{root}: #{inspect(DaisyClasses.find(html))}"
  end
end
