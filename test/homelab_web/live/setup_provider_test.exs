defmodule HomelabWeb.SetupProviderTest do
  @moduledoc """
  Setup's authentication step: installing Authentik, following its release, linking a
  provider, and signing in there once. The release is run by the real `DockerEngine` against
  `Homelab.Test.NetnsDaemon`.
  """
  use HomelabWeb.ConnCase, async: false

  @moduletag :capture_log

  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.{
    Accounts,
    Config,
    Deployments,
    Infrastructure,
    Repo,
    Settings,
    SignInProvider,
    StackDaemon
  }

  alias Homelab.Accounts.User
  alias Homelab.Auth.BreakGlass
  alias Homelab.Authentik.Roles
  alias Homelab.Deployments.{Deployment, Environment, ReleaseRunner, Releases}
  alias Homelab.Test.{FakeAutHair, FakeAuthentik, NetnsDaemon}
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    StackDaemon.put_env(:orchestrator, Homelab.Orchestrators.DockerEngine)
    StackDaemon.put_env(:docker_client, Homelab.Mocks.DockerClient)
    StackDaemon.put_env(:ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    StackDaemon.put_env(:await_health_interval_ms, 1)
    StackDaemon.put_env(:failed_install_retry_ms, 1)
    StackDaemon.put_env(:set_up_authentik_interval_ms, 1)
    StackDaemon.put_env(:set_up_authentik_patience_ms, 0)

    Settings.set("setup_completed", "false")
    Settings.set("base_domain", "example.com")
    Settings.set("tls_enforced", "true")

    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.DnsProvider, :create_record, fn _zone, _rec -> {:ok, %{id: "rec"}} end)
    stub(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, _id -> :ok end)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)

    # Nobody has signed in yet.
    Repo.delete_all(User)

    %{
      conn: browser(),
      daemon: daemon,
      fake: FakeAuthentik.start(permissions: FakeAuthentik.every_right())
    }
  end

  @install %{"domain" => "id.example.com", "space" => "new", "email" => "casey@example.com"}
  @authentik %{"address" => "https://auth.example.com", "token" => "hiab-token"}

  # A new one, in which nobody is signed in, at the address HIAB is known by.
  defp browser, do: %{unauthenticated_conn() | host: HomelabWeb.Endpoint.host()}

  # The same browser once more, with its session.
  defp again(conn), do: conn |> get(~p"/setup") |> recycle() |> Map.put(:host, conn.host)

  defp step(conn, way \\ nil) do
    path = if way, do: ~p"/setup?step=3&way=#{way}", else: ~p"/setup?step=3"
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  # Traefik serves its own, while the apps' names have one.
  defp without_certificate,
    do: StackDaemon.put_env(:tls_probe_result, %{"example.com" => :self_signed})

  # What the page does by itself after a while.
  defp asked_again(view) do
    send(view.pid, :ask_certificate)
    render_async(view)
  end

  # HIAB is known by an https:// address.
  defp at_https do
    config = Application.fetch_env!(:homelab, HomelabWeb.Endpoint)
    url = Keyword.merge(config[:url], scheme: "https", port: 443)
    change = &HomelabWeb.Endpoint.config_change([{HomelabWeb.Endpoint, &1}], [])
    change.(Keyword.put(config, :url, url))
    on_exit(fn -> change.(config) end)
  end

  defp install(view, answers \\ %{}) do
    view
    |> form("#install-provider-form", install: Map.merge(@install, answers))
    |> render_submit()

    render_async(view, 5_000)
  end

  # The release the install started, with Authentik's first token known to the fake.
  defp release!(fake) do
    release = Homelab.Authentik.installing()

    worker =
      Enum.find(Repo.all(Deployment), fn app ->
        Deployments.get_deployment!(app.id).app_template.source_id == "worker"
      end)

    {:ok, env} = Environment.values(worker.id)
    FakeAuthentik.put_first_token(fake, env[Roles.first_variables().token])
    release
  end

  defp answer(view, params),
    do: view |> form("#link-provider-form", provider: params) |> render_change()

  defp test_it(view) do
    view |> element("#link-provider-test") |> render_click()
    render_async(view, 5_000)
  end

  defp link_it(view) do
    view |> form("#link-provider-form") |> render_submit()
    render_async(view, 5_000)
  end

  describe "the step" do
    test "offers to install one, to link one, and another OIDC provider", %{conn: conn} do
      view = step(conn)

      assert has_element?(view, "#setup-way-install[aria-current=true]", "Install one")
      assert has_element?(view, "#install-provider-form")
      assert has_element?(view, ".hl-auth-actions #install-provider-submit", "Install Authentik")
      assert DaisyClasses.find(render(view)) == []

      view |> element("#setup-way-link") |> render_click()
      assert has_element?(view, "#link-provider-form")
      assert has_element?(view, ".hl-auth-actions #link-provider-submit[disabled]")
      refute has_element?(view, "#install-provider-form")
      assert DaisyClasses.find(render(view)) == []

      view |> element("#setup-way-oidc") |> render_click()
      assert has_element?(view, "#oidc-form")
    end

    test "starts on the OIDC client once there is one", %{conn: conn} do
      Settings.set("oidc_issuer", "https://login.example.com")
      Settings.set("oidc_client_id", "hiab")
      assert has_element?(step(conn), "#setup-way-oidc[aria-current=true]")
    end
  end

  describe "installing Authentik" do
    test "suggests an address and a new space, and says what is set up", %{conn: conn} do
      view = step(conn)

      assert has_element?(view, "#install-provider-domain[value='id.example.com']")
      assert has_element?(view, "#install-provider-space option[selected]", "New space: Identity")
      assert has_element?(view, "#install-provider-consequences", "homelab-hiab")
      refute has_element?(view, "#install-provider-acme-email")
    end

    test "says on the field what is wrong, and installs nothing", %{conn: conn} do
      view = step(conn)
      install(view, %{"domain" => "id.example.org", "email" => "casey"})

      assert has_element?(view, "#install-provider-domain[aria-invalid=true]")
      assert has_element?(view, "#install-provider-form", "has to be under example.com")
      assert has_element?(view, "#install-provider-email[aria-invalid=true]")
      assert Repo.all(Deployment) == []
    end

    test "asks for the address certificates are registered with when there is none",
         %{conn: conn} do
      without_certificate()
      Settings.set("acme_dns_api_token", "cf-token")
      view = step(conn)
      assert has_element?(view, "#install-provider-acme-email")

      install(view, %{"acme_email" => "casey@example.com"})
      assert has_element?(view, "#provider-progress")
      assert Infrastructure.acme_email() == "casey@example.com"
    end

    test "asks for it also when the certificate is gone by then", %{conn: conn} do
      view = step(conn)
      refute has_element?(view, "#install-provider-acme-email")

      without_certificate()
      install(view)
      render_async(view)
      assert has_element?(view, "#install-provider-acme-email")
      assert Repo.all(Deployment) == []
    end

    test "is refused while HIAB can't ask for a certificate", %{conn: conn} do
      without_certificate()
      {:ok, _} = Infrastructure.put_acme_email("casey@example.com")

      view = step(conn)
      install(view)

      assert has_element?(view, "#install-provider-error", "HIAB has no Cloudflare token")
      assert Repo.all(Deployment) == []
    end

    test "says why it is refused, and keeps the answers", %{conn: conn} do
      without_certificate()
      Settings.set("acme_dns_api_token", "cf-token")
      {:ok, _} = Infrastructure.put_acme_email("casey@example.com")
      StackDaemon.put_env(:dns_readiness_check, false)

      view = step(conn)
      install(view, %{"domain" => "login.example.com"})

      assert has_element?(view, "#install-provider-error", "example.com is not in DNS")
      assert has_element?(view, "#install-provider-domain[value='login.example.com']")
      refute has_element?(view, "#install-provider-submit[disabled]")
      assert Repo.all(Deployment) == []
    end

    test "shows how far it is, to whoever opens the page too", %{conn: conn} do
      view = step(conn)
      install(view)

      assert has_element?(view, "#setup-title", "Installing Authentik")
      assert has_element?(view, "#provider-progress-space[data-status=done]", "Identity")
      assert has_element?(view, "#provider-progress-db[data-status=waiting]", "PostgreSQL")
      assert has_element?(view, "#provider-progress-address", "id.example.com")
      assert has_element?(view, "#provider-progress-admin", "casey@example.com")
      assert has_element?(view, "#setup-next[disabled]")
      refute has_element?(view, "#setup-ways")
      assert DaisyClasses.find(render(view)) == []

      assert has_element?(step(conn), "#provider-progress-apps[data-status=waiting]")
    end

    test "then shows the admin's password, and asks to sign in there", context do
      view = step(context.conn)
      install(view)
      release = release!(context.fake)

      ReleaseRunner.run(release.id, owner: "t")
      assert Releases.get_release(release.id).status == :running
      _ = :sys.get_state(view.pid)

      password = SignInProvider.admin_password(SignInProvider.current())
      assert has_element?(view, "#provider-admin", password)
      assert has_element?(view, "#provider-admin", "akadmin")
      assert has_element?(view, "#provider-admin a[href='https://id.example.com']")

      assert has_element?(
               view,
               "#provider-confirm-form[method=post][action='/auth/oidc/confirm'] " <>
                 "#provider-confirm-sign-in",
               "Sign in to Authentik"
             )

      refute has_element?(view, "#setup-next")
      assert DaisyClasses.find(render(view)) == []
    end

    test "shows the password in no other browser, and says how to get it", context do
      mine = again(context.conn)
      view = step(mine)
      install(view)
      ReleaseRunner.run(release!(context.fake).id, owner: "t")
      _ = :sys.get_state(view.pid)
      password = SignInProvider.admin_password(SignInProvider.current())

      # The browser that installed it, on a page opened anew.
      assert has_element?(step(mine), "#provider-admin", password)

      {:ok, other, html} = live(browser(), ~p"/setup?step=3")
      refute html =~ password
      refute render(other) =~ password
      refute has_element?(other, "#provider-admin")
      assert has_element?(other, "#provider-admin-elsewhere a[href='/auth/break-glass']")
      assert has_element?(other, "#provider-admin-arm", BreakGlass.arm_command())
      assert DaisyClasses.find(render(other)) == []

      # And with what that says to do.
      {:ok, breakglass} = Accounts.get_or_create_breakglass_admin()
      assert has_element?(step(log_in_user(browser(), breakglass)), "#provider-admin", password)
    end

    test "says what the browser loses at HIAB's own address, before it goes on there", context do
      tunnel = again(%{context.conn | host: "192.0.2.7"})
      view = step(tunnel)
      install(view)
      ReleaseRunner.run(release!(context.fake).id, owner: "t")
      view = step(tunnel)
      leaves = "#provider-confirm-leaves"

      assert has_element?(view, "#provider-admin")
      assert has_element?(view, "#provider-confirm-elsewhere")
      assert has_element?(view, leaves, "Write the first password down")
      refute has_element?(view, "#provider-confirm-leaves-arm")

      # Somebody who came in with break-glass has to do that again there.
      {:ok, breakglass} = Accounts.get_or_create_breakglass_admin()
      view = browser() |> log_in_user(breakglass) |> Map.put(:host, "192.0.2.7") |> step()
      assert has_element?(view, leaves, "Write the first password down")
      assert has_element?(view, "#provider-confirm-leaves-arm", BreakGlass.arm_command())
      assert DaisyClasses.find(render(view)) == []

      # At that address nothing is lost.
      refute has_element?(step(log_in_user(browser(), breakglass)), leaves)
    end

    test "marks each part while it runs, and once it is done", context do
      view = step(context.conn)
      install(view)
      release = release!(context.fake)
      test = self()

      seen = fn ->
        _ = :sys.get_state(view.pid)

        for key <- ~w(db apps address access client), into: %{} do
          [status] =
            view
            |> element("#provider-progress-#{key}")
            |> render()
            |> LazyHTML.from_fragment()
            |> LazyHTML.attribute("data-status")

          {key, status}
        end
      end

      server = release.deployment_id
      NetnsDaemon.on_create(context.daemon, server, fn -> send(test, {:seen, seen.()}) end)
      ReleaseRunner.run(release.id, owner: "t")

      assert_received {:seen, %{"db" => "done", "apps" => "running", "address" => "waiting"}}
    end

    test "says why it failed, and can be tried again", context do
      view = step(context.conn)
      install(view)
      release = release!(context.fake)
      FakeAuthentik.fail(context.fake, "POST", "/providers/oauth2/", 403)

      assert {:cancel, _} = ReleaseRunner.run(release.id, owner: "t")
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#provider-failure", "Authentik answered HTTP 403")
      assert has_element?(view, "#install-provider-form")
      assert has_element?(view, "#install-provider-email[value='casey@example.com']")
      refute has_element?(view, "#provider-progress")
      assert Repo.all(Deployment) == []

      # And so it does for somebody who opens the page later.
      assert has_element?(step(context.conn), "#provider-failure", "HTTP 403")

      FakeAuthentik.heal(context.fake)
      install(view)
      assert has_element?(view, "#provider-progress")
      refute has_element?(view, "#provider-failure")
    end
  end

  describe "linking Authentik" do
    test "tests it, shows what it found, and links it", %{conn: conn, fake: fake} do
      view = step(conn, "link")
      answer(view, @authentik)
      assert has_element?(view, "#link-provider-submit[disabled]")

      test_it(view)
      assert has_element?(view, "#link-provider-found", "Authentik 2026.11.1")
      assert has_element?(view, "#link-provider-sign-in-flow option[value='flow-implicit']")
      assert has_element?(view, "#link-provider-signing-key option[value='key-self-signed']")
      assert has_element?(view, "#link-provider-forward-auth", "Apps can be set to SSO")
      assert FakeAuthentik.made_by_hiab(fake) == []
      assert DaisyClasses.find(render(view)) == []

      link_it(view)
      assert has_element?(view, "#flash-info", "Authentik is linked.")
      assert has_element?(view, "#provider-confirm-sign-in", "Sign in to Authentik")
      refute has_element?(view, "#provider-admin")
      assert SignInProvider.pending()
    end

    test "uses the sign-in flow that was chosen", %{conn: conn} do
      view = step(conn, "link")
      answer(view, @authentik)
      test_it(view)
      answer(view, %{"authorization_flow" => "flow-explicit"})
      link_it(view)

      assert SignInProvider.current()["access"]["authorization_flow"] == "flow-explicit"
    end

    test "names what the token may not do, and links nothing", %{conn: conn} do
      missing = ["authentik_core.add_application", "authentik_outposts.change_outpost"]
      fake = FakeAuthentik.start(permissions: FakeAuthentik.every_right() -- missing)

      view = step(conn, "link")
      answer(view, @authentik)
      test_it(view)

      assert has_element?(view, "#link-provider-error", "HIAB can't use this Authentik")
      assert has_element?(view, "#link-provider-error", "change outposts, create applications")
      assert has_element?(view, "#link-provider-submit[disabled]")
      assert FakeAuthentik.made_by_hiab(fake) == []
    end

    test "says when it can't be reached, and when it does not answer", %{conn: conn, fake: fake} do
      view = step(conn, "link")
      answer(view, @authentik)

      for {outcome, said} <- [econnrefused: "can't be reached", timeout: "did not answer in time"] do
        FakeAuthentik.heal(fake)
        FakeAuthentik.fail(fake, "GET", "/core/users/me/", outcome)
        test_it(view)
        assert has_element?(view, "#link-provider-error", said)
      end
    end

    test "another token needs another test", %{conn: conn} do
      view = step(conn, "link")
      answer(view, @authentik)
      test_it(view)
      answer(view, %{"token" => "another"})

      refute has_element?(view, "#link-provider-report")
      assert has_element?(view, "#link-provider-submit[disabled]")
    end

    test "asks for the address certificates are registered with when there is none",
         %{conn: conn, fake: fake} do
      without_certificate()
      view = step(conn, "link")
      answer(view, @authentik)
      test_it(view)

      link_it(view)
      assert has_element?(view, "#link-provider-error", "Enter one email address")
      assert FakeAuthentik.made_by_hiab(fake) == []

      answer(view, %{"acme_email" => "casey@example.com"})
      link_it(view)
      assert SignInProvider.pending()
      assert Infrastructure.acme_email() == "casey@example.com"
    end

    test "says what is missing for a certificate before somebody signs in there, and no longer",
         %{conn: conn} do
      {:ok, _} = SignInProvider.link("authentik", @authentik)
      notice = "#provider-confirm-certificate"
      without_certificate()
      view = step(conn)
      refute has_element?(view, notice)

      at_https()
      view = step(conn)
      assert has_element?(view, notice, "HIAB has no Cloudflare token")

      Settings.set("acme_dns_api_token", "cf-token")
      asked_again(view)
      assert has_element?(view, notice, "Enter the ACME email in Settings")

      {:ok, _} = Infrastructure.put_acme_email("casey@example.com")
      StackDaemon.put_env(:dns_readiness_check, false)
      asked_again(view)
      assert has_element?(view, notice, "example.com is not in DNS")

      StackDaemon.put_env(:dns_readiness_check, true)
      asked_again(view)
      assert has_element?(view, notice, "opens without a warning")

      Application.put_env(:homelab, :tls_probe_result, :healthy)
      asked_again(view)
      refute has_element?(view, notice)
    end

    test "asks for the certificate beside the page, not each time it is shown", %{conn: conn} do
      {:ok, _} = SignInProvider.link("authentik", @authentik)
      at_https()
      without_certificate()
      Settings.set("acme_dns_api_token", "cf-token")
      {:ok, _} = Infrastructure.put_acme_email("casey@example.com")
      test = self()

      StackDaemon.put_env(:dns_readiness_check, fn domain ->
        send(test, {:looked_up, domain, self()})
        true
      end)

      view = step(conn)
      assert_receive {:looked_up, "example.com", asking}
      refute asking == view.pid

      for _ <- 1..3 do
        view |> element("button[phx-click=open_provider_unlink]") |> render_click()
        view |> element("#unlink-provider-cancel") |> render_click()
      end

      refute_received {:looked_up, _, _}
    end

    test "a link that fails says why, and keeps the answers", %{conn: conn, fake: fake} do
      view = step(conn, "link")
      answer(view, @authentik)
      test_it(view)
      FakeAuthentik.fail(fake, "POST", "/providers/oauth2/", 500)
      link_it(view)

      assert has_element?(view, "#link-provider-error", "Authentik was not linked")
      assert has_element?(view, "#link-provider-address[value='https://auth.example.com']")
      assert SignInProvider.current() == nil
      assert FakeAuthentik.made_by_hiab(fake) == []
    end
  end

  test "links an aut.hair, with a client of its own", %{conn: conn} do
    fake = FakeAutHair.start()
    view = step(conn, "link")
    answer(view, %{"kind" => "aut_hair"})
    refute has_element?(view, "#link-provider-token")

    answer(view, %{
      "address" => "https://aut.example.com",
      "client_id" => "7",
      "client_secret" => "secret"
    })

    test_it(view)
    assert has_element?(view, "#link-provider-found", "the client may register others")
    refute has_element?(view, "#link-provider-sign-in-flow")
    link_it(view)

    assert has_element?(view, "#provider-confirm-sign-in", "Sign in to aut.hair")
    assert map_size(FakeAutHair.clients(fake)) == 1
  end

  describe "once there is a provider" do
    setup do
      {:ok, _} = SignInProvider.link("authentik", @authentik)
      :ok
    end

    test "setup is not finished before somebody signed in there", %{conn: conn} do
      {:ok, view, _html} = conn |> live(~p"/setup?step=5") |> follow_redirect(conn)

      assert has_element?(view, "#flash-error", "sign in at Authentik once")
      assert has_element?(view, "#provider-confirm-sign-in")
      refute Settings.setup_completed?()
    end

    test "goes on to the first space when somebody has", %{conn: conn} do
      %{"client" => client} = SignInProvider.pending()
      kim = %{"sub" => "a", "email" => "kim@example.com"}
      {:ok, kim} = SignInProvider.confirm(kim, nil, client)
      view = conn |> log_in_user(kim) |> step()

      assert has_element?(view, "#setup-provider", "HIAB signs people in at Authentik")
      view |> element("#setup-next") |> render_click()
      assert_patch(view, ~p"/setup?step=4")
      assert has_element?(view, "#step4-form")
    end

    test "the sign-in begins at HIAB's own address, for it comes back there", %{conn: conn} do
      view = step(%{conn | host: "192.0.2.7"})
      refute has_element?(view, "#provider-confirm-form")

      assert has_element?(
               view,
               "#provider-confirm-elsewhere[href='#{HomelabWeb.Endpoint.url()}/setup?step=3']"
             )

      refute has_element?(view, "#provider-confirm-leaves")
    end

    test "another base domain in step 1 says what stops working first", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=1")
      refute has_element?(view, "#setup-domain-warning")

      view
      |> form("#step1-form", step1: %{base_domain: "home.example.com"})
      |> render_change()

      assert has_element?(
               view,
               "#setup-domain-warning",
               "Authentik checks the apps on SSO under example.com only."
             )

      assert DaisyClasses.find(render(view)) == []
    end

    test "another one can be used instead", %{conn: conn, fake: fake} do
      view = step(conn)
      view |> element("#setup-unlink-provider") |> render_click()
      assert has_element?(view, "#unlink-provider-dialog", "Authentik keeps running.")
      assert DaisyClasses.find(render(view)) == []

      view |> element("#unlink-provider-confirm") |> render_click()
      render_async(view, 5_000)

      assert has_element?(view, "#setup-ways")
      assert has_element?(view, "#flash-info", "Authentik is unlinked. It still runs.")
      assert SignInProvider.current() == nil
      assert Config.forward_auth_address() == nil
      assert FakeAuthentik.made_by_hiab(fake) == []
    end

    test "one that does not answer can be left as it is", %{conn: conn, fake: fake} do
      FakeAuthentik.fail(fake, "PATCH", "/outposts/", :econnrefused)
      view = step(conn)
      view |> element("#setup-unlink-provider") |> render_click()
      view |> element("#unlink-provider-confirm") |> render_click()
      render_async(view, 5_000)

      assert has_element?(view, "#unlink-provider-error", "Authentik can't be reached")
      assert SignInProvider.current()

      view |> element("#unlink-provider-leave") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#setup-ways")
      assert SignInProvider.current() == nil
    end
  end
end
