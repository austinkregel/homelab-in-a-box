defmodule HomelabWeb.SetupRedesignTest do
  @moduledoc """
  First-run setup on the design system: the `auth_page` flow frame with its stepper on every
  step, each step's cards and actions in every state the step can be in, and no daisyUI class
  in any render.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Docker.UnavailableClient
  alias Homelab.StackDaemon
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Settings.set("setup_completed", "false")

    # Nothing pins an orchestrator, as in production: step 2 starts on the one in effect.
    original = Application.get_env(:homelab, :orchestrator)
    Application.put_env(:homelab, :orchestrator, nil)
    Homelab.Config.reset_inferred_orchestrator()

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, original)
      Homelab.Config.reset_inferred_orchestrator()
    end)

    :ok
  end

  @steps ["Instance", "Infrastructure", "Authentication", "First space", "Done"]

  defp no_daisy!(html) do
    assert DaisyClasses.find(html) == []
    html
  end

  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp texts(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(fn node -> node |> LazyHTML.text() |> String.split() |> Enum.join(" ") end)
  end

  # The frame every step shares: the brand with "Initial setup", the compact stepper with
  # `current` marked and the steps before it done, and the step's title as the h1.
  defp assert_frame(view, html, current, title) do
    assert has_element?(view, "#setup.hl-auth .hl-auth-brand", "Homelab-in-a-box")
    assert has_element?(view, "#setup .hl-auth-brand .hl-subtle", "Initial setup")
    assert has_element?(view, "#setup .hl-auth-flow #setup-steps.hl-stepper.hl-stepper-compact")
    assert texts(html, "#setup-steps .hl-stepper-label") == @steps

    assert texts(html, "#setup-steps [aria-current=step] .hl-stepper-label") == [
             Enum.at(@steps, current - 1)
           ]

    assert length(texts(html, "#setup-steps .hl-stepper-step.hl-stepper-done")) == current - 1
    assert text(view, "#setup-title") == title
    no_daisy!(html)
  end

  defp configure_oidc do
    Homelab.Settings.set("oidc_issuer", "https://auth.example.com")
    Homelab.Settings.set("oidc_client_id", "homelab")
  end

  defp docker_info(info) do
    prev = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    on_exit(fn -> Application.put_env(:homelab, :docker_client, prev) end)

    stub(Homelab.Mocks.DockerClient, :get, fn "/info", _opts -> {:ok, info} end)
  end

  defp discovery_doc(issuer, extra \\ %{}) do
    Map.merge(
      %{
        "issuer" => issuer,
        "authorization_endpoint" => "#{issuer}/authorize",
        "token_endpoint" => "#{issuer}/token",
        "userinfo_endpoint" => "#{issuer}/userinfo",
        "jwks_uri" => "#{issuer}/jwks",
        "grant_types_supported" => ["authorization_code", "refresh_token"],
        "scopes_supported" => ["openid", "email", "profile"],
        "response_types_supported" => ["code"]
      },
      extra
    )
  end

  defp discover(view, bypass, doc) do
    Bypass.expect_once(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.resp(200, Jason.encode!(doc))
    end)

    view
    |> form("#oidc-form", %{"oidc" => %{"oidc_issuer" => "http://localhost:#{bypass.port}"}})
    |> render_change()

    render_click(view, "discover_oidc", %{})
  end

  describe "step 1, Instance" do
    test "the instance form is the step's card, submitted by Next", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/setup")

      assert_frame(view, html, 1, "Configure your Homelab instance")
      assert has_element?(view, "section.hl-card form#step1-form.hl-auth-body")
      assert has_element?(view, "#step1-form label.hl-field", "Instance name")
      assert has_element?(view, "#step1-form input.hl-input[name='step1[instance_name]']")
      assert has_element?(view, "#step1-form label.hl-field", "Base domain")
      assert has_element?(view, "#step1-form input.hl-input.hl-mono[name='step1[base_domain]']")

      assert has_element?(
               view,
               ".hl-auth-actions #setup-next.hl-btn-primary[type=submit][form=step1-form]",
               "Next"
             )

      refute has_element?(view, "#setup-back")
    end

    test "Next saves the instance and moves to Infrastructure", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      view
      |> form("#step1-form", %{
        "step1" => %{"instance_name" => "Lab", "base_domain" => "lab.example.com"}
      })
      |> render_submit()

      html = render(view)
      assert_frame(view, html, 2, "Verify infrastructure connectivity")
      assert Homelab.Settings.get("instance_name") == "Lab"
      assert Homelab.Settings.get("base_domain") == "lab.example.com"
    end
  end

  describe "step 3, Authentication with another OIDC provider" do
    test "the provider values card lists what the client needs", %{conn: conn} do
      Homelab.Settings.set("base_domain", "lab.example.com")
      {:ok, view, html} = live(conn, ~p"/setup?step=3&way=oidc")

      assert_frame(view, html, 3, "Sign-in provider")
      assert has_element?(view, "#setup-provider-values.hl-kv .hl-kv-head", "Provider values")

      assert has_element?(
               view,
               "#setup-provider-values .hl-kv-aside",
               "Enter these when you create the client"
             )

      assert texts(html, "#setup-provider-values .hl-kv-row .hl-kv-key") == [
               "Redirect / callback URL",
               "Sign-out / post-logout URL",
               "Required scopes",
               "Grant type",
               "Client type"
             ]

      assert texts(html, "#setup-provider-values .hl-kv-value .hl-mono") == [
               "https://lab.example.com/auth/oidc/callback",
               "https://lab.example.com"
             ]

      assert texts(html, "#setup-provider-values .hl-tag") == ["openid", "email", "profile"]

      assert has_element?(
               view,
               "#setup-provider-values button.hl-btn-icon[aria-label='Copy redirect URL'][data-copy-text='https://lab.example.com/auth/oidc/callback']"
             )

      assert has_element?(
               view,
               "#setup-provider-values button.hl-btn-icon[aria-label='Copy sign-out URL'][data-copy-text='https://lab.example.com']"
             )
    end

    test "before discovery the form asks for the issuer and offers no client fields",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      assert has_element?(view, "section.hl-card form#oidc-form.hl-auth-body")
      assert has_element?(view, "#oidc-form label.hl-field", "OIDC issuer URL")

      assert has_element?(
               view,
               "#oidc-form input.hl-input.hl-mono[type=url][name='oidc[oidc_issuer]'][phx-blur=discover_oidc]"
             )

      assert has_element?(view, "#setup-oidc-discovery-hint.hl-help")
      refute has_element?(view, "#setup-oidc-discovery")
      refute has_element?(view, "#oidc-form input[name='oidc[oidc_client_id]']")
      assert has_element?(view, ".hl-auth-actions #setup-back", "Back")
      assert has_element?(view, ".hl-auth-actions #setup-test-oidc.hl-btn-secondary")

      assert has_element?(
               view,
               ".hl-auth-actions #setup-next.hl-btn-primary[type=submit][form=oidc-form]"
             )
    end

    test "a successful discovery names what the issuer supports and shows the client fields",
         %{conn: conn} do
      bypass = Bypass.open()
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      html = discover(view, bypass, discovery_doc("http://localhost:#{bypass.port}"))

      no_daisy!(html)
      refute has_element?(view, "#setup-oidc-discovery-hint")

      assert has_element?(
               view,
               "#setup-oidc-discovered.hl-notice.hl-success strong",
               "OIDC discovery successful"
             )

      assert text(view, "#setup-oidc-discovered p") ==
               "Authorization code and refresh token are supported. Device code is not supported."

      assert has_element?(view, "#oidc-form input.hl-input.hl-mono[name='oidc[oidc_client_id]']")

      assert has_element?(
               view,
               "#oidc-form input[type=password][name='oidc[oidc_client_secret]']"
             )
    end

    test "an issuer that supports everything says so in one sentence", %{conn: conn} do
      bypass = Bypass.open()
      issuer = "http://localhost:#{bypass.port}"
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      discover(
        view,
        bypass,
        discovery_doc(issuer, %{"device_authorization_endpoint" => "#{issuer}/device"})
      )

      assert text(view, "#setup-oidc-discovered p") ==
               "Authorization code, device code and refresh token are supported."
    end

    test "a failed discovery is an error notice and no client fields", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      view
      |> form("#oidc-form", %{"oidc" => %{"oidc_issuer" => "http://localhost:1"}})
      |> render_change()

      html = render_click(view, "discover_oidc", %{})

      no_daisy!(html)

      assert has_element?(
               view,
               "#setup-oidc-discovery-failed.hl-notice.hl-error[role=alert] strong",
               "Failed to discover OIDC configuration"
             )

      assert text(view, "#setup-oidc-discovery-failed p") =~ "Could not reach"
      refute has_element?(view, "#oidc-form input[name='oidc[oidc_client_id]']")
    end

    test "Test connection reports success", %{conn: conn} do
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "GET", "/", fn conn -> Plug.Conn.resp(conn, 200, "ok") end)

      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      view
      |> form("#oidc-form", %{"oidc" => %{"oidc_issuer" => "http://localhost:#{bypass.port}/"}})
      |> render_change()

      html = view |> element("#setup-test-oidc") |> render_click()

      no_daisy!(html)

      assert has_element?(
               view,
               "#setup-oidc-test-result.hl-notice.hl-success[role=status] strong",
               "Connection successful"
             )
    end

    test "Test connection does not follow the provider to another address", %{conn: conn} do
      bypass = Bypass.open()

      # A second request, to where this sends it, fails the test.
      Bypass.expect_once(bypass, "GET", "/", fn conn ->
        conn |> Plug.Conn.put_resp_header("location", "/login") |> Plug.Conn.resp(302, "")
      end)

      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")
      issuer = "http://localhost:#{bypass.port}"
      view |> form("#oidc-form", %{"oidc" => %{"oidc_issuer" => issuer}}) |> render_change()
      view |> element("#setup-test-oidc") |> render_click()
      assert has_element?(view, "#setup-oidc-test-result", "Connection successful")
    end

    test "Test connection reports a failure", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      html = view |> element("#setup-test-oidc") |> render_click()

      no_daisy!(html)

      assert has_element?(
               view,
               "#setup-oidc-test-result.hl-notice.hl-error[role=alert] strong",
               "Enter an OIDC Issuer URL first"
             )
    end

    test "Back returns to Infrastructure", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      view |> element("#setup-back") |> render_click()

      assert_frame(view, render(view), 2, "Verify infrastructure connectivity")
    end
  end

  describe "step 2, Infrastructure" do
    test "before the live connection the Docker check is in progress", %{conn: conn} do
      html = conn |> get(~p"/setup?step=2") |> html_response(200)

      no_daisy!(html)
      assert texts(html, "#setup-docker-checking") == ["Checking Docker connection..."]
      assert texts(html, "#setup-docker") == []
    end

    test "an unreachable daemon is an error notice with the reason", %{conn: conn} do
      StackDaemon.put_env(:docker_client, UnavailableClient)
      {:ok, view, html} = live(conn, ~p"/setup?step=2")

      assert_frame(view, html, 2, "Verify infrastructure connectivity")

      assert has_element?(
               view,
               "#setup-docker-error.hl-notice.hl-error strong",
               "Docker not connected"
             )

      assert text(view, "#setup-docker-error p") ==
               "Connection failed: :docker_unavailable"

      refute has_element?(view, "#setup-docker-checking")
    end

    test "a reachable daemon is a card of its facts", %{conn: conn} do
      docker_info(%{
        "ServerVersion" => "27.3.1",
        "Containers" => 41,
        "Images" => 38,
        "Swarm" => %{"LocalNodeState" => "inactive"}
      })

      {:ok, view, html} = live(conn, ~p"/setup?step=2")

      no_daisy!(html)
      assert has_element?(view, "#setup-docker.hl-kv .hl-kv-head", "Docker")

      assert has_element?(
               view,
               "#setup-docker .hl-kv-aside .hl-state.hl-ink-success",
               "Connected"
             )

      assert texts(html, "#setup-docker .hl-kv-row .hl-kv-key") ==
               ["Version", "Containers", "Images", "Swarm"]

      assert texts(html, "#setup-docker .hl-kv-row .hl-kv-value") ==
               ["27.3.1", "41", "38", "Inactive"]

      assert has_element?(view, "#setup-docker .hl-kv-value .hl-mono", "27.3.1")
      refute has_element?(view, "#setup-docker-swarm .hl-state")
      refute has_element?(view, "#setup-docker-error")
    end

    test "an active swarm is shown as a success state", %{conn: conn} do
      docker_info(%{"ServerVersion" => "27.3.1", "Swarm" => %{"LocalNodeState" => "active"}})

      {:ok, view, _html} = live(conn, ~p"/setup?step=2")

      assert has_element?(view, "#setup-docker-swarm .hl-state.hl-ink-success", "Active")
    end

    test "each driver is a row: the selected one says so, the others offer Choose",
         %{conn: conn} do
      orchestrators = Homelab.Config.orchestrators()
      [selected | others] = orchestrators
      assert others != [], "needs a second orchestrator to show Choose"
      [gateway | _] = Homelab.Config.gateways()

      Homelab.Settings.set("orchestrator", selected.driver_id())
      Homelab.Settings.set("gateway", nil)

      {:ok, view, html} = live(conn, ~p"/setup?step=2")

      no_daisy!(html)
      assert has_element?(view, "#setup-orchestrators .hl-heading h2", "Container orchestrator")

      for mod <- orchestrators do
        row = "#setup-orchestrators .hl-list #orchestrator-#{mod.driver_id()}.hl-item"
        assert has_element?(view, "#{row} .hl-item-status[aria-label='#{mod.display_name()}']")
        assert has_element?(view, "#{row} .hl-item-title", mod.display_name())
        assert has_element?(view, "#{row} .hl-item-sub", mod.description())
      end

      selected_id = "orchestrator-#{selected.driver_id()}"
      assert has_element?(view, "##{selected_id}-selected.hl-pill.hl-primary", "Selected")
      refute has_element?(view, "##{selected_id}-choose")

      for mod <- others do
        assert has_element?(
                 view,
                 "#orchestrator-#{mod.driver_id()}-choose.hl-btn-sm[phx-click=select_orchestrator][phx-value-driver='#{mod.driver_id()}']",
                 "Choose"
               )

        refute has_element?(view, "#orchestrator-#{mod.driver_id()}-selected")
      end

      assert has_element?(view, "#setup-gateways .hl-heading h2", "Reverse proxy")

      assert has_element?(
               view,
               "#setup-gateways .hl-heading .hl-subtle",
               "Routes traffic to your apps via their domains on ports 80/443"
             )

      gateway_id = "gateway-#{gateway.driver_id()}"
      assert has_element?(view, "##{gateway_id} .hl-item-sub", gateway.description())
      refute has_element?(view, "##{gateway_id}-selected")

      assert has_element?(
               view,
               "##{gateway_id}-choose.hl-btn-sm[phx-click=select_gateway][phx-value-driver='#{gateway.driver_id()}']",
               "Choose"
             )

      html = view |> element("##{gateway_id}-choose") |> render_click()

      no_daisy!(html)
      assert has_element?(view, "##{gateway_id}-selected.hl-pill.hl-primary", "Selected")
      refute has_element?(view, "##{gateway_id}-choose")
    end

    test "Next records the chosen drivers and moves to Authentication", %{conn: conn} do
      [_current, other | _] = Homelab.Config.orchestrators()
      [gateway | _] = Homelab.Config.gateways()
      Homelab.Settings.set("gateway", nil)
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")

      view |> element("#orchestrator-#{other.driver_id()}-choose") |> render_click()
      view |> element("#gateway-#{gateway.driver_id()}-choose") |> render_click()

      view
      |> element(".hl-auth-actions #setup-next[phx-click=save_infrastructure]")
      |> render_click()

      assert_frame(view, render(view), 3, "Sign-in provider")
      assert Homelab.Settings.get("orchestrator") == other.driver_id()
      assert Homelab.Settings.get("gateway") == gateway.driver_id()
    end

    test "Next with no orchestrator recorded stays on the step", %{conn: conn} do
      StackDaemon.put_env(:docker_client, UnavailableClient)
      Homelab.Settings.set("orchestrator", nil)
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")

      refute has_element?(view, "#setup-orchestrators .hl-pill")
      html = view |> element("#setup-next") |> render_click()

      no_daisy!(html)
      assert html =~ "Please select an orchestrator."
      assert has_element?(view, "#setup-orchestrators")
    end
  end

  describe "step 4, First space" do
    test "the space form is the step's card, submitted by Create space", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/setup?step=4")

      assert_frame(view, html, 4, "Create your first space")
      assert has_element?(view, "section.hl-card form#step4-form.hl-auth-body")
      assert has_element?(view, "#step4-form label.hl-field", "Space name")
      assert has_element?(view, "#step4-form input[name='tenant[name]'][phx-blur=generate_slug]")
      assert has_element?(view, "#step4-form input.hl-input.hl-mono[name='tenant[slug]']")
      assert text(view, "#setup-slug-help") == "Lowercase letters, numbers, and hyphens only."
      assert has_element?(view, ".hl-auth-actions #setup-back")

      assert has_element?(
               view,
               ".hl-auth-actions #setup-create-space.hl-btn-primary[type=submit][form=step4-form]",
               "Create space"
             )
    end

    test "an invalid slug is reported on the field", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=4")

      html =
        view
        |> form("#step4-form", %{"tenant" => %{"name" => "Media", "slug" => "-bad-"}})
        |> render_submit()

      no_daisy!(html)
      assert has_element?(view, "#step4-form input[name='tenant[slug]'][aria-invalid=true]")
      assert html =~ "must be lowercase alphanumeric with hyphens"
      refute has_element?(view, "#setup-complete")
    end
  end

  describe "step 5, Done" do
    test "creating the space finishes setup and lists what was configured", %{conn: conn} do
      configure_oidc()
      Homelab.Settings.set("instance_name", "Lab")
      Homelab.Settings.set("base_domain", "lab.example.com")

      {:ok, view, _html} = live(conn, ~p"/setup?step=4")

      view
      |> form("#step4-form", %{"tenant" => %{"name" => "Media", "slug" => "media"}})
      |> render_submit()

      html = render(view)

      assert_frame(view, html, 5, "You’re all set")
      assert Homelab.Settings.setup_completed?()
      assert has_element?(view, "#setup-complete.hl-kv .hl-kv-head", "Setup complete")

      assert texts(html, "#setup-complete .hl-kv-row .hl-kv-key") ==
               ["Instance", "Domain", "First space"]

      assert text(view, "#setup-complete-instance .hl-kv-value") == "Lab"
      assert has_element?(view, "#setup-complete-domain .hl-kv-value .hl-mono", "lab.example.com")
      assert text(view, "#setup-complete-space .hl-kv-value") == "Media"

      assert has_element?(
               view,
               ".hl-auth-actions a#setup-go-to-dashboard.hl-btn-primary[href='/']",
               "Go to dashboard"
             )

      refute has_element?(view, "#setup-back")
    end
  end
end
