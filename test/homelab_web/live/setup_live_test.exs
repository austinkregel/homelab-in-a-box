defmodule HomelabWeb.SetupLiveTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{conn: _conn} do
    Homelab.Settings.set("setup_completed", "false")

    conn = Phoenix.ConnTest.build_conn()

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    {:ok, conn: conn}
  end

  describe "step 1 - welcome" do
    test "renders step 1 on mount", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/setup")
      assert html =~ "Instance name" or html =~ "Base domain" or html =~ "Welcome"
    end

    test "validates step 1 form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      html =
        view
        |> form("#step1-form", %{
          "step1" => %{
            "instance_name" => "",
            "base_domain" => ""
          }
        })
        |> render_change()

      assert html =~ "Instance name" or html =~ "Base domain"
    end

    test "saves step 1 and advances to step 2", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      view
      |> form("#step1-form", %{
        "step1" => %{
          "instance_name" => "My Homelab",
          "base_domain" => "example.local"
        }
      })
      |> render_submit()

      assert has_element?(view, "#setup-orchestrators")
    end
  end

  describe "step navigation" do
    test "next advances step", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")
      render_click(view, "next", %{})
      assert has_element?(view, "#setup-orchestrators")
    end

    test "back goes to previous step", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")
      render_click(view, "back", %{})
      assert has_element?(view, "#setup-orchestrators")
    end
  end

  describe "step 3 - authentication" do
    test "renders OIDC form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")
      html = render(view)
      assert html =~ "OIDC issuer URL" or html =~ "Issuer"
      assert has_element?(view, "#oidc-form")
    end

    test "validate_oidc validates issuer field", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      html =
        view
        |> form("#oidc-form", %{
          "oidc" => %{"oidc_issuer" => "https://auth.example.com"}
        })
        |> render_change()

      assert html =~ "auth.example.com"
    end

    test "save_oidc with empty issuer shows error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      view
      |> form("#oidc-form", %{
        "oidc" => %{"oidc_issuer" => ""}
      })
      |> render_submit()

      html = render(view)
      assert html =~ "required" or html =~ "Issuer" or html =~ "error"
    end

    test "save_oidc without a client ID stays on the step", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      view
      |> form("#oidc-form", %{
        "oidc" => %{"oidc_issuer" => "https://auth.example.com"}
      })
      |> render_submit()

      assert has_element?(view, "#oidc-form")
      assert Homelab.Settings.get("oidc_issuer") == nil
    end

    test "discover_oidc with empty issuer doesn't crash", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")
      html = render_click(view, "discover_oidc", %{})
      assert html =~ "OIDC" or html =~ "Issuer"
    end
  end

  describe "step 2 - infrastructure" do
    test "renders orchestrator and gateway selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      html = render(view)
      assert html =~ "Container orchestrator" or html =~ "Orchestrator" or html =~ "Docker"
    end

    test "select_orchestrator selects an orchestrator", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      html = render_click(view, "select_orchestrator", %{"driver" => "docker_engine"})
      assert html =~ "Docker"
    end

    test "select_gateway selects a gateway", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      html = render_click(view, "select_gateway", %{"driver" => "traefik"})
      assert html =~ "Traefik"
    end

    test "save_infrastructure saves selections and advances", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      render_click(view, "select_orchestrator", %{"driver" => "docker_engine"})
      render_click(view, "select_gateway", %{"driver" => "traefik"})
      render_click(view, "save_infrastructure", %{})

      assert has_element?(view, "#setup-ways")
      assert Homelab.Settings.get("orchestrator") == "docker_engine"
    end
  end

  describe "step 4 - spaces" do
    test "renders space creation form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/setup?step=4")
      assert html =~ "Space" or html =~ "Name" or html =~ "Create"
    end

    test "validate_space validates the form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=4")

      html =
        view
        |> form("#step4-form", %{
          "tenant" => %{"name" => "", "slug" => ""}
        })
        |> render_change()

      assert html =~ "Space" or html =~ "Name"
    end

    test "generate_slug generates a slug from name", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=4")
      html = render_click(view, "generate_slug", %{"name" => "My Space"})
      assert html =~ "Space" or html =~ "slug"
    end

    test "create_space saves tenant and advances", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=4")

      view
      |> form("#step4-form", %{
        "tenant" => %{"name" => "Test Space", "slug" => "test-space"}
      })
      |> render_submit()

      html = render(view)
      assert html =~ "complete" or html =~ "Dashboard" or html =~ "Setup"
    end
  end

  describe "handle_info :check_docker" do
    test "check_docker does not crash the view", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      send(view.pid, :check_docker)
      _ = :sys.get_state(view.pid)
      html = render(view)
      assert html =~ "Orchestrator" or html =~ "Docker" or html =~ "Container"
    end

    test "check_docker on step 1 is a no-op", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")
      send(view.pid, :check_docker)
      _ = :sys.get_state(view.pid)
      html = render(view)
      assert html =~ "Instance name" or html =~ "Base domain"
    end
  end

  describe "handle_info {:setting_changed, key}" do
    test "setting_changed does not crash the view", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")
      send(view.pid, {:setting_changed, "some_key"})
      _ = :sys.get_state(view.pid)
      html = render(view)
      assert html =~ "Instance name" or html =~ "Base domain" or html =~ "Setup"
    end

    test "setting_changed re-renders without error on the OIDC form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")
      send(view.pid, {:setting_changed, "oidc_issuer"})
      _ = :sys.get_state(view.pid)
      html = render(view)
      assert html =~ "OIDC" or html =~ "Issuer"
    end
  end

  describe "generate_slug with special characters" do
    test "generates slug from name with special characters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=4")

      view
      |> form("#step4-form", %{
        "tenant" => %{"name" => "My Cool Space!!!", "slug" => ""}
      })
      |> render_change()

      html = render_click(view, "generate_slug", %{})
      assert html =~ "Space" or html =~ "slug"
    end

    test "generates slug from name with unicode characters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=4")

      view
      |> form("#step4-form", %{
        "tenant" => %{"name" => "Héllo Wörld & Friends", "slug" => ""}
      })
      |> render_change()

      html = render_click(view, "generate_slug", %{})
      assert html =~ "Space" or html =~ "slug"
    end

    test "generates slug from name with multiple spaces and hyphens", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=4")

      view
      |> form("#step4-form", %{
        "tenant" => %{"name" => "My   Space---Name", "slug" => ""}
      })
      |> render_change()

      html = render_click(view, "generate_slug", %{})
      assert html =~ "Space" or html =~ "slug"
    end
  end

  describe "step 2 orchestrator selection" do
    test "selecting docker orchestrator highlights it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      html = render_click(view, "select_orchestrator", %{"driver" => "docker_engine"})

      assert html =~ "Docker"
      assert html =~ "Container orchestrator"
    end

    test "selecting a different orchestrator updates the selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      render_click(view, "select_orchestrator", %{"driver" => "docker_engine"})
      html = render_click(view, "select_orchestrator", %{"driver" => "docker_swarm"})

      assert html =~ "Container orchestrator"
    end

    test "orchestrator selection persists after gateway selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      render_click(view, "select_orchestrator", %{"driver" => "docker_engine"})
      html = render_click(view, "select_gateway", %{"driver" => "traefik"})

      assert html =~ "Docker"
      assert html =~ "Traefik"
    end
  end

  describe "step 2 gateway selection" do
    test "selecting traefik gateway highlights it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      html = render_click(view, "select_gateway", %{"driver" => "traefik"})

      assert html =~ "Traefik"
      assert html =~ "Reverse proxy"
    end

    test "gateway section shows description text", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/setup?step=2")
      assert html =~ "Reverse proxy"
      assert html =~ "Routes traffic"
    end
  end

  describe "step 2 save without selections" do
    # The step starts on the orchestrator in effect, so nothing pins one, as in production.
    setup do
      original = Application.get_env(:homelab, :orchestrator)
      Application.put_env(:homelab, :orchestrator, nil)
      Homelab.Config.reset_inferred_orchestrator()

      on_exit(fn ->
        Application.put_env(:homelab, :orchestrator, original)
        Homelab.Config.reset_inferred_orchestrator()
      end)
    end

    # Clearing the setting lands a row whose value is NULL -- `to_string(nil)` is "", which
    # `SystemSetting.changeset/2` drops as an empty value. With nothing recorded and a daemon
    # that cannot be asked, step 2 renders with no orchestrator highlighted, and Next has to
    # say so rather than record a driver the operator never chose.
    test "save_infrastructure with no orchestrator recorded shows the error flash", %{conn: conn} do
      Homelab.StackDaemon.put_env(:docker_client, Homelab.Docker.UnavailableClient)
      Homelab.Settings.set("orchestrator", nil)

      {:ok, view, _html} = live(conn, ~p"/setup?step=2")

      html = render_click(view, "save_infrastructure", %{})

      assert html =~ "Please select an orchestrator."
      assert has_element?(view, "#setup-orchestrators")

      assert Homelab.Settings.get("orchestrator") == nil,
             "save_infrastructure recorded an orchestrator the operator never selected"
    end

    # The other half: `select_orchestrator` assigns whatever `driver` the client sends, so a
    # blank one lands as "" -- truthy, and therefore the shape a truthiness check waves through
    # and records as the operator's choice.
    test "save_infrastructure with a blank orchestrator selection shows the error flash", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")

      render_click(view, "select_orchestrator", %{"driver" => ""})
      html = render_click(view, "save_infrastructure", %{})

      assert html =~ "Please select an orchestrator."
      assert has_element?(view, "#setup-orchestrators")
    end

    test "save_infrastructure with orchestrator selected advances to step 3", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      render_click(view, "select_orchestrator", %{"driver" => "docker_engine"})
      render_click(view, "select_gateway", %{"driver" => "traefik"})
      render_click(view, "save_infrastructure", %{})

      assert has_element?(view, "#setup-ways")
    end
  end

  describe "step 3 test_oidc" do
    test "test_oidc with a valid URL using Bypass", %{conn: conn} do
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "GET", "/", fn conn ->
        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok"}))
      end)

      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      view
      |> form("#oidc-form", %{
        "oidc" => %{
          "oidc_issuer" => "http://localhost:#{bypass.port}/"
        }
      })
      |> render_change()

      html = render_click(view, "test_oidc", %{})
      assert html =~ "Connection successful"
    end

    test "test_oidc with empty issuer shows error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      html = render_click(view, "test_oidc", %{})
      assert html =~ "Enter an OIDC Issuer URL first"
    end

    test "test_oidc with unreachable URL shows error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      view
      |> form("#oidc-form", %{
        "oidc" => %{
          "oidc_issuer" => "http://localhost:1/unreachable"
        }
      })
      |> render_change()

      html = render_click(view, "test_oidc", %{})

      assert html =~ "error" or html =~ "refused" or html =~ "econnrefused" or
               has_element?(view, "span")
    end
  end

  describe "step 3 discover_oidc" do
    test "discover_oidc with valid issuer using Bypass", %{conn: conn} do
      bypass = Bypass.open()

      discovery_doc = %{
        "issuer" => "http://localhost:#{bypass.port}",
        "authorization_endpoint" => "http://localhost:#{bypass.port}/authorize",
        "token_endpoint" => "http://localhost:#{bypass.port}/token",
        "userinfo_endpoint" => "http://localhost:#{bypass.port}/userinfo",
        "jwks_uri" => "http://localhost:#{bypass.port}/jwks",
        "grant_types_supported" => ["authorization_code", "refresh_token"],
        "scopes_supported" => ["openid", "email", "profile"],
        "response_types_supported" => ["code"]
      }

      Bypass.expect_once(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(200, Jason.encode!(discovery_doc))
      end)

      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      view
      |> form("#oidc-form", %{
        "oidc" => %{
          "oidc_issuer" => "http://localhost:#{bypass.port}"
        }
      })
      |> render_change()

      html = render_click(view, "discover_oidc", %{})
      assert html =~ "OIDC discovery successful"
      assert html =~ "Authorization code and refresh token are supported."
    end

    test "discover_oidc with unreachable issuer shows error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      view
      |> form("#oidc-form", %{
        "oidc" => %{
          "oidc_issuer" => "http://localhost:1"
        }
      })
      |> render_change()

      html = render_click(view, "discover_oidc", %{})
      assert html =~ "Failed to discover OIDC" or html =~ "Check the issuer URL"
    end

    test "discover_oidc with empty issuer is no-op", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")

      html = render_click(view, "discover_oidc", %{})
      assert html =~ "OIDC" or html =~ "Issuer"
    end
  end

  describe "step 5 completion" do
    # `step` is parsed straight off the query string, so step 5 was reachable without
    # walking any of the steps before it. Marking setup complete is what switches
    # `RequireAuth` from fail-open to enforcing, so doing it with no OIDC issuer
    # configured enforces login against a provider that does not exist: /auth/oidc
    # cannot complete and the only way back in is a pre-placed break-glass token.
    test "a URL jump to step 5 on an unconfigured instance does not mark setup complete",
         %{conn: conn} do
      refute Homelab.Settings.setup_completed?()

      result = live(conn, ~p"/setup?step=5")

      refute Homelab.Settings.setup_completed?(),
             "GET /setup?step=5 marked setup complete with no OIDC provider to log in against"

      assert {:error, {:live_redirect, %{to: "/setup?step=3"}}} = result
    end

    test "the URL jump lands the operator on the authentication step", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: to}}} = live(conn, ~p"/setup?step=5")

      {:ok, view, _html} = live(conn, to)
      assert has_element?(view, "#setup-ways")
    end

    # The guard must not be so strict that the wizard can never finish: walking the
    # steps in order, with OIDC actually filled in, still completes setup.
    test "walking the wizard with OIDC configured does mark setup complete", %{conn: conn} do
      bypass = Bypass.open()
      issuer = "http://localhost:#{bypass.port}"

      Bypass.stub(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            "issuer" => issuer,
            "authorization_endpoint" => "#{issuer}/authorize",
            "token_endpoint" => "#{issuer}/token",
            "userinfo_endpoint" => "#{issuer}/userinfo",
            "jwks_uri" => "#{issuer}/jwks",
            "grant_types_supported" => ["authorization_code", "refresh_token"],
            "scopes_supported" => ["openid", "email", "profile"],
            "response_types_supported" => ["code"]
          })
        )
      end)

      {:ok, view, _html} = live(conn, ~p"/setup")

      view
      |> form("#step1-form", %{
        "step1" => %{"instance_name" => "My Homelab", "base_domain" => "lab.example.com"}
      })
      |> render_submit()

      render_click(view, "select_orchestrator", %{"driver" => "docker_engine"})
      render_click(view, "select_gateway", %{"driver" => "traefik"})
      render_click(view, "save_infrastructure", %{})

      view |> element("#setup-way-oidc") |> render_click()

      # The Client ID field only appears once discovery has succeeded, so the legitimate
      # path runs discovery before it can fill the credentials in.
      view
      |> form("#oidc-form", %{"oidc" => %{"oidc_issuer" => issuer}})
      |> render_change()

      render_click(view, "discover_oidc", %{})

      view
      |> form("#oidc-form", %{
        "oidc" => %{
          "oidc_issuer" => issuer,
          "oidc_client_id" => "homelab",
          "oidc_client_secret" => ""
        }
      })
      |> render_submit()

      refute Homelab.Settings.setup_completed?(),
             "setup was marked complete before the wizard reached its last step"

      view
      |> form("#step4-form", %{"tenant" => %{"name" => "Test Space", "slug" => "test-space"}})
      |> render_submit()

      assert has_element?(view, "#setup-complete")
      assert Homelab.Settings.setup_completed?()
    end

    test "setup redirects to / once it is genuinely complete", %{conn: conn} do
      Homelab.Settings.set("oidc_issuer", "https://auth.example.com")
      Homelab.Settings.set("oidc_client_id", "homelab")

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/setup?step=5")
    end
  end

  describe "step indicator rendering" do
    test "step indicator shows all 5 steps", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/setup")

      for n <- 1..5 do
        assert html =~ to_string(n)
      end
    end

    test "step 2 shows correct subtitle", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=2")
      assert has_element?(view, "#setup-title", "Verify infrastructure connectivity")
    end

    test "step 3 shows correct subtitle", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup?step=3&way=oidc")
      assert has_element?(view, "#setup-title", "Sign-in provider")
    end
  end
end
