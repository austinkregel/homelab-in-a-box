defmodule HomelabWeb.SettingsProviderTest do
  @moduledoc """
  The sign-in provider in Settings › Authentication: getting one, what there is, and letting
  it go. `HomelabWeb.SetupProviderTest` has the forms themselves, which setup shares.
  """
  use HomelabWeb.ConnCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.{Audit, Config, Settings, SignInProvider, StackDaemon}
  alias Homelab.Test.{FakeAutHair, FakeAuthentik}
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global

  @authentik %{"address" => "https://auth.example.com", "token" => "hiab-token"}

  setup do
    StackDaemon.put_env(:docker_client, Homelab.Mocks.DockerClient)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _ -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      "/networks/" <> _, _ -> {:ok, %{"Driver" => "bridge"}}
      path, _ -> {:error, {:not_found, path}}
    end)

    stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)

    Settings.set("base_domain", "lab.example.com")
    Settings.set("tls_enforced", "true")
    %{fake: FakeAuthentik.start(permissions: FakeAuthentik.every_right())}
  end

  defp link!(_context \\ %{}) do
    {:ok, provider} = SignInProvider.link("authentik", @authentik)
    %{provider: provider}
  end

  defp sign_in!(%{provider: %{"client" => client}}) do
    kim = %{"sub" => "a", "email" => "kim@example.com"}
    {:ok, _} = SignInProvider.confirm(kim, admin(), client)
    :ok
  end

  defp admin, do: Homelab.Repo.one!(Homelab.Accounts.User)

  # The section, once the provider has answered.
  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=authentication")
    render_async(view, 5_000)
    assert DaisyClasses.find(render(view)) == []
    view
  end

  defp values(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{selector} input")
    |> LazyHTML.attribute("value")
  end

  describe "without a provider" do
    test "says that apps on SSO can't be reached, and how to get one", %{conn: conn} do
      view = open(conn)

      assert has_element?(view, "#provider-none.hl-warning", "No sign-in provider")
      assert has_element?(view, "#open-provider-install", "Install a provider")
      assert has_element?(view, "#open-provider-link", "Link one you run")
      assert has_element?(view, "#oidc-settings")
      refute has_element?(view, "#provider-danger")
    end

    test "an address set by hand is kept, and nothing is asked of its operator", %{conn: conn} do
      Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
      Settings.set("oidc_issuer", "https://login.example.com")
      view = open(conn)

      refute has_element?(view, "#provider-none.hl-warning")
      assert has_element?(view, "#provider-none.hl-info", "HIAB is not linked to a provider")
      assert has_element?(view, "#forward-auth-address[value='http://authelia:9091/api/verify']")
      assert has_element?(view, "#oidc-issuer[value='https://login.example.com']")
      refute has_element?(view, "#forward-auth-set-by")
    end

    test "installs one, and shows how far it is", %{conn: conn, user: user} do
      view = open(conn)
      view |> element("#open-provider-install") |> render_click()

      assert has_element?(view, "#install-provider-dialog #install-provider-form")
      assert has_element?(view, "#install-provider-email[value='#{user.email}']")
      assert DaisyClasses.find(render(view)) == []

      view |> element("#install-provider-cancel") |> render_click()
      refute has_element?(view, "#install-provider-dialog")

      view |> element("#open-provider-install") |> render_click()
      view |> form("#install-provider-form") |> render_submit()
      render_async(view, 5_000)

      refute has_element?(view, "#install-provider-dialog")
      assert has_element?(view, "#provider-installing #provider-progress-db")
      refute has_element?(view, "#provider-none")
      assert has_element?(open(conn), "#provider-installing")
    end

    test "names the apps on SSO an Authentik would not check", %{conn: conn} do
      insert(:deployment,
        domain: "app.example.org",
        exposure_mode_override: "sso_protected",
        external_id: "a"
      )

      view = open(conn)
      view |> element("#open-provider-install") |> render_click()
      assert has_element?(view, "#provider-outside", "app.example.org")
    end

    test "says before an install what becomes of apps on SSO and of the address by hand",
         %{conn: conn} do
      view = open(conn)
      view |> element("#open-provider-install") |> render_click()
      refute has_element?(view, "#install-provider-sso")
      refute has_element?(view, "#provider-replaces-address")
      view |> element("#install-provider-cancel") |> render_click()

      Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
      insert(:deployment, exposure_mode_override: "sso_protected", external_id: "a")
      view |> element("#open-provider-install") |> render_click()

      assert has_element?(
               view,
               "#install-provider-sso",
               "1 app on SSO will ask the new Authentik"
             )

      assert has_element?(view, "#install-provider-sso", "Only akadmin has an account there")
      assert has_element?(view, "#provider-replaces-address", "http://authelia:9091/api/verify")
    end

    test "says so when HIAB's client is still there, for sign-in stays where it is then",
         context do
      link!() |> sign_in!()
      :ok = SignInProvider.unlink()
      Settings.set("forward_auth_address", "http://authelia:9091/api/verify")

      tested = fn ->
        view = open(context.conn)
        view |> element("#open-provider-link") |> render_click()
        view |> form("#link-provider-form", provider: @authentik) |> render_change()
        view |> element("#link-provider-test") |> render_click()
        render_async(view, 5_000)
        view
      end

      view = tested.()
      assert has_element?(view, "#link-provider-sign-in", "Stays at Authentik")
      assert has_element?(view, "#provider-replaces-address", "http://authelia:9091/api/verify")
      refute has_element?(view, "#link-provider-moves")

      # Somebody deleted it there.
      client = SignInProvider.unlinked()["client"]
      path = "/providers/oauth2/#{client["provider"]}/"
      FakeAuthentik.fail(context.fake, "GET", path, 404)
      view = tested.()
      assert has_element?(view, "#link-provider-sign-in", "New OIDC client")
      assert has_element?(view, "#link-provider-moves")
    end

    test "links one, and says that sign-in moves once somebody has signed in there",
         %{conn: conn, user: user} do
      Settings.set("oidc_issuer", "https://login.example.com")
      view = open(conn)
      view |> element("#open-provider-link") |> render_click()
      assert has_element?(view, "#link-provider-dialog #link-provider-form")

      view |> form("#link-provider-form", provider: @authentik) |> render_change()
      view |> element("#link-provider-test") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#link-provider-moves", "Sign-in to HIAB moves to Authentik")
      assert has_element?(view, "#link-provider-moves", "Break-glass is not armed.")

      view |> form("#link-provider-form") |> render_submit()
      render_async(view, 5_000)

      assert has_element?(view, "#flash-info", "Authentik is linked.")
      # Opened at another address than HIAB's own, where the sign-in could not come back to.
      assert has_element?(view, "#provider-waits #provider-confirm-elsewhere")
      view = open(%{conn | host: HomelabWeb.Endpoint.host()})
      assert has_element?(view, "#provider-waits form[method=post] #provider-confirm-sign-in")
      assert has_element?(view, "#provider", "Authentik 2026.11.1")
      # Until then the client from before is the one in use, and can be changed.
      assert has_element?(view, "#oidc-settings #oidc-issuer[value='https://login.example.com']")
      refute has_element?(view, "#provider-sign-in")

      assert [entry] =
               Enum.filter(Audit.list_recent(), &(&1.action == "sign_in_provider.link"))

      assert entry.user_id == user.id
      refute inspect(entry) =~ "hiab-token"
    end
  end

  describe "with a provider people sign in at" do
    setup [:link!, :sign_in!]

    test "shows it, HIAB's client and what Traefik asks", %{conn: conn, provider: provider} do
      view = open(conn)

      assert has_element?(view, "#provider [aria-label=Running]")
      assert has_element?(view, "#provider", "auth.example.com")
      assert has_element?(view, "#provider-open[href='https://auth.example.com']")
      assert has_element?(view, "#provider-checked", "Checked just now")
      assert has_element?(view, "#provider-emails .hl-success", "Verified")

      assert values(view, "#provider-issuer") == [provider["client"]["issuer"]]
      assert values(view, "#provider-client-id") == ["homelab-hiab"]
      assert has_element?(view, "#provider-redirect-uri .hl-success", "Registered in Authentik")
      assert has_element?(view, "#forward-auth-set-by", "Set when Authentik was linked")
      assert has_element?(view, "#setting-forward-auth-headers", "X-authentik-email")
      refute has_element?(view, "#oidc-settings")
      refute has_element?(view, "#oidc-lockout-warning")
      refute has_element?(view, "#provider-waits")
      refute has_element?(view, "#provider-none")
      refute render(view) =~ provider["client"]["client_secret"]
      refute render(view) =~ "hiab-token"
    end

    test "only the forward auth address can be saved", %{conn: conn, provider: provider} do
      view = open(conn)

      view
      |> element("#settings-form")
      |> render_submit(%{
        "oidc" => %{"issuer" => "https://other.example.com"},
        "forward_auth" => %{"forward_auth_address" => "http://other:9000/check"}
      })

      assert Settings.get("oidc_issuer") == provider["client"]["issuer"]
      assert Config.forward_auth_address() == "http://other:9000/check"
      refute has_element?(view, "#forward-auth-set-by")
    end

    test "says when people can change their own address", %{conn: conn, fake: fake} do
      FakeAuthentik.put_settings(fake, %{"default_user_change_email" => true})
      view = open(conn)
      assert has_element?(view, "#provider-emails .hl-warning", "Not verified")
      assert has_element?(view, "#provider-emails", "People can change their own in Authentik")
    end

    test "says why it does not answer, and asks again", %{conn: conn, fake: fake} do
      FakeAuthentik.fail(fake, "GET", "/admin/settings/", :econnrefused)
      view = open(conn)

      assert has_element?(view, "#provider [aria-label='Not answering']")
      assert has_element?(view, "#provider-error", "Authentik can't be reached")

      FakeAuthentik.heal(fake)
      send(view.pid, :check_provider)
      render_async(view, 5_000)
      refute has_element?(view, "#provider-error")
      assert has_element?(view, "#provider [aria-label=Running]")
    end

    test "registers the address HIAB has now", %{conn: conn, fake: fake, provider: provider} do
      moved =
        put_in(SignInProvider.current()["client"]["redirect_uris"], ["https://old.example.com/cb"])

      :ok = SignInProvider.use_provider(moved)
      assert provider["client"]["client_id"] == moved["client"]["client_id"]

      view = open(conn)
      assert has_element?(view, "#provider-redirect-uri .hl-warning", "Not registered")

      FakeAuthentik.fail(fake, "PATCH", "/providers/oauth2/", 403)
      view |> element("#register-provider-redirect") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#flash-error", "Authentik answered HTTP 403")

      FakeAuthentik.heal(fake)
      view |> element("#register-provider-redirect") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#provider-redirect-uri .hl-success", "Registered in Authentik")
    end

    test "says before it is unlinked what becomes of the apps on SSO", %{conn: conn} do
      view = open(conn)
      view |> element("#open-provider-unlink") |> render_click()
      assert has_element?(view, "#unlink-provider-sso", "None")
      view |> element("#unlink-provider-cancel") |> render_click()

      insert(:deployment, exposure_mode_override: "sso_protected", external_id: "c-1")
      view |> element("#open-provider-unlink") |> render_click()
      row = "#unlink-provider-sso"
      assert has_element?(view, row, "asks Authentik until its next deploy")
      assert has_element?(view, row, "After that nobody can open it")
    end

    test "says what stops working before another base domain is saved", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=general")
      warning = "#general-base-domain-warning"
      refute has_element?(view, warning)

      change = fn domain ->
        view |> form("#settings-form", general: %{base_domain: domain}) |> render_change()
      end

      change.("Lab.example.com ")
      refute has_element?(view, warning)

      change.("home.example.com")
      assert has_element?(view, warning, "checks the apps on SSO under lab.example.com only")
      assert has_element?(view, warning, "Unlink Authentik before you change the domain")

      :ok = SignInProvider.unlink()
      change.("other.example.com")
      refute has_element?(view, warning)
    end

    test "says how much is bound to what it deletes at Authentik", %{conn: conn, fake: fake} do
      notice = "#unlink-provider-bindings"
      view = open(conn)

      opened = fn ->
        view |> element("#open-provider-unlink") |> render_click()
        render_async(view, 5_000)
      end

      opened.()
      refute has_element?(view, notice)
      view |> element("#unlink-provider-cancel") |> render_click()

      FakeAuthentik.bind(fake, "hiab-forward-auth", 3)
      FakeAuthentik.bind(fake, "homelab-hiab", 1)
      opened.()
      assert has_element?(view, notice, "3 policies, groups or people are bound")
      assert has_element?(view, notice, "everybody with an account there can open every app")
      view |> element("#unlink-provider-cancel") |> render_click()

      # A token somebody made need not have the right to see them.
      without = FakeAuthentik.every_right() -- ["authentik_policies.view_policybinding"]
      FakeAuthentik.permit(fake, FakeAuthentik.token(), without)
      opened.()
      assert has_element?(view, notice, "HIAB could not see whether")

      view |> element("#unlink-provider-confirm") |> render_click()
      render_async(view, 5_000)
      assert [%{"pk" => "homelab-hiab-1"}] = FakeAuthentik.all(fake, "policies/bindings")
    end

    test "unlinks it, and goes on signing people in there", %{conn: conn, user: user} do
      issuer = Settings.get("oidc_issuer")
      view = open(conn)
      view |> element("#open-provider-unlink") |> render_click()

      assert has_element?(view, "#unlink-provider-sign-in", "Stays at Authentik")
      view |> element("#unlink-provider-cancel") |> render_click()
      assert SignInProvider.current()

      view |> element("#open-provider-unlink") |> render_click()
      view |> element("#unlink-provider-confirm") |> render_click()
      render_async(view, 5_000)

      assert has_element?(view, "#flash-info", "Authentik is unlinked. It still runs.")
      assert has_element?(view, "#provider-none")
      assert has_element?(view, "#oidc-issuer[value='#{issuer}']")
      assert has_element?(view, "#forward-auth-address:not([value])")

      assert [%{user_id: user_id}] =
               Enum.filter(Audit.list_recent(), &(&1.action == "sign_in_provider.unlink"))

      assert user_id == user.id
    end
  end

  test "an Authentik HIAB installed is shown in its space, with its first password",
       %{conn: conn} do
    %{provider: provider} = link!()

    app =
      insert(:deployment,
        tenant: insert(:tenant, name: "Identity"),
        domain: "auth.example.com"
      )

    :ok =
      SignInProvider.use_provider(
        Map.merge(provider, %{"deployment_id" => app.id, "admin_password" => "first-password"})
      )

    view = open(conn)
    assert has_element?(view, "#provider", "In Identity")
    assert has_element?(view, "#provider-admin", "first-password")
    assert has_element?(view, "#forward-auth-set-by", "Set by the Authentik install")
    assert has_element?(view, "#provider-unlink-row", "Authentik keeps running in Identity.")

    view |> element("#open-provider-unlink") |> render_click()

    assert has_element?(
             view,
             "#unlink-provider-password",
             "Write down Authentik's first password"
           )
  end

  test "an aut.hair says with each sign-in whether the address is verified", %{conn: conn} do
    FakeAutHair.start()

    {:ok, _} =
      SignInProvider.link("aut_hair", %{
        "address" => "https://aut.example.com",
        "client_id" => "7",
        "client_secret" => "secret"
      })

    view = open(conn)
    assert has_element?(view, "#provider", "aut.hair")
    assert has_element?(view, "#provider-emails", "aut.hair says with each sign-in")
    refute has_element?(view, "#provider-emails .hl-pill")

    view |> element("#open-provider-unlink") |> render_click()
    assert has_element?(view, "#unlink-provider-consequences")
    refute has_element?(view, "#unlink-provider-bindings")
  end
end
