defmodule HomelabWeb.SettingsLiveTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups.TargetConfig
  alias Homelab.Backups.Targets.{LocalDisk, S3}

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{conn: conn} do
    tenant = insert(:tenant)
    template = insert(:app_template)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    Homelab.Settings.set("instance_name", "Test Lab")
    Homelab.Settings.set("base_domain", "lab.test.local")

    {:ok, conn: conn, tenant: tenant, template: template}
  end

  describe "mount" do
    test "renders settings page with general section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings")
      assert html =~ "Settings"
      assert html =~ "General"
    end

    test "shows section navigation sidebar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, "#settings-nav a", "General")
      assert has_element?(view, "#settings-nav a", "Authentication")
      assert has_element?(view, "#settings-nav a", "Infrastructure")
      assert has_element?(view, "#settings-nav a", "DNS & Domains")
      assert has_element?(view, "#settings-nav a", "Registries")
      assert has_element?(view, "#settings-nav a", "Users")
      refute has_element?(view, "#settings-nav a", "Danger Zone")
    end

    test "general section shows instance name and base domain", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings")
      assert html =~ "Test Lab"
      assert html =~ "lab.test.local"
    end
  end

  describe "adoption root" do
    alias Homelab.Deployments.AdoptionPolicy

    setup do
      on_exit(fn ->
        Homelab.Settings.evict("adoption_root")
        Application.delete_env(:homelab, :adoption_root)
      end)

      :ok
    end

    # The adoption root is the ONE thing that decides whether discovery sees anything, and
    # it had no UI -- so a scan that matched nothing looked like "nothing to import" rather
    # than "you are looking in the wrong place". Its default is System.user_home() <>
    # "/homelab", which inside the app's own container is /root/homelab: a path no host
    # bind mount will ever start with.
    test "the root can be set, and it changes what counts as adoptable", %{conn: conn} do
      mounts = [%{type: "bind", source: "/home/austin/.homelab/plex/config", target: "/config"}]

      refute AdoptionPolicy.service_in_scope?("plex", mounts),
             "the default root should not match a real host path"

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      view
      |> form("#settings-form", storage: %{"adoption_root" => "/home/austin/.homelab"})
      |> render_submit()

      assert AdoptionPolicy.adoption_root() == "/home/austin/.homelab"
      assert AdoptionPolicy.service_in_scope?("plex", mounts)
    end

    test "a relative root is refused rather than silently matching nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      html =
        view
        |> form("#settings-form", storage: %{"adoption_root" => "~/.homelab"})
        |> render_submit()

      assert html =~ "absolute host path"
      assert Homelab.Settings.get_cached("adoption_root") == nil
    end

    # Infrastructure's storage-roots save used to store any non-blank value, "~/x"
    # included; both roots now share the absolute-path rule.
    test "\"~/x\" is refused for both roots in one save", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      html =
        view
        |> form("#settings-form", storage: %{"adoption_root" => "~/x", "managed_root" => "~/x"})
        |> render_submit()

      assert html =~ "The adoption root must be an absolute host path."
      assert html =~ "The managed root must be an absolute host path."
      assert Homelab.Settings.get_cached("adoption_root") == nil
      assert Homelab.Settings.get_cached("managed_root") == nil
      assert has_element?(view, "#settings-savebar", "Adoption root")
      assert has_element?(view, "#settings-savebar", "Managed root")
    end
  end

  describe "managed root" do
    alias Homelab.Deployments.PermanentHome

    setup do
      on_exit(fn ->
        Homelab.Settings.evict("managed_root")
        Application.delete_env(:homelab, :managed_root)
        Application.delete_env(:homelab, :containerized)
      end)

      :ok
    end

    # The managed root decides where adopted BYTES land, so a containerized install with
    # nothing set had the daemon writing the operator's data to the HOST's
    # /root/homelab-managed — a directory nobody chose.
    test "the root can be set from Infrastructure, beside the adoption root",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      view
      |> form("#settings-form", storage: %{"managed_root" => "/mnt/tank/homelab-managed"})
      |> render_submit()

      assert PermanentHome.fetch_managed_root() == {:ok, "/mnt/tank/homelab-managed"}
    end

    test "a relative root is refused, with the same rule as the adoption root",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      html =
        view
        |> form("#settings-form", storage: %{"managed_root" => "~/homelab-managed"})
        |> render_submit()

      assert html =~ "absolute host path"
      assert Homelab.Settings.get_cached("managed_root") == nil
    end

    test "a refused root stays in the save bar while a valid one beside it saves",
         %{conn: conn} do
      on_exit(fn ->
        Homelab.Settings.evict("adoption_root")
        Application.delete_env(:homelab, :adoption_root)
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      html =
        view
        |> form("#settings-form",
          storage: %{"adoption_root" => "/srv/appdata", "managed_root" => "~/homelab-managed"}
        )
        |> render_submit()

      assert html =~ "The managed root must be an absolute host path."
      assert Homelab.Settings.get_cached("managed_root") == nil
      assert Homelab.Settings.get("adoption_root") == "/srv/appdata"
      assert has_element?(view, "#settings-savebar", "Managed root")
      refute has_element?(view, "#settings-savebar", "Adoption root")
    end

    test "an unset root on a containerized install is called out, not pre-filled with a guess",
         %{conn: conn} do
      prev = Application.get_env(:homelab, :managed_root)
      Application.delete_env(:homelab, :managed_root)
      Homelab.Settings.evict("managed_root")
      Application.put_env(:homelab, :containerized, true)

      on_exit(fn ->
        if prev, do: Application.put_env(:homelab, :managed_root, prev)
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "import"})

      assert html =~ "imports that copy data are blocked"
      refute html =~ ~s(value="/root/homelab-managed")
    end
  end

  describe "OIDC configuration" do
    @discovery %{
      "issuer" => "https://auth.example.com",
      "authorization_endpoint" => "https://auth.example.com/authorize",
      "token_endpoint" => "https://auth.example.com/token",
      "userinfo_endpoint" => "https://auth.example.com/userinfo",
      "jwks_uri" => "https://auth.example.com/.well-known/jwks.json",
      "response_types_supported" => ["code"]
    }

    defp serve_discovery(bypass) do
      Bypass.expect(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(Map.put(@discovery, "issuer", "http://localhost:#{bypass.port}"))
        )
      end)
    end

    test "the panel was read-only; OIDC can now be configured from it", %{conn: conn} do
      bypass = Bypass.open()
      serve_discovery(bypass)
      issuer = "http://localhost:#{bypass.port}"

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "authentication"})

      view
      |> form("#settings-form",
        oidc: %{"issuer" => issuer, "client_id" => "homelab", "client_secret" => "s3cret"}
      )
      |> render_submit()

      assert Homelab.Settings.get("oidc_issuer") == issuer
      assert Homelab.Settings.get("oidc_client_id") == "homelab"
      # Round-trips through encryption.
      assert Homelab.Settings.get("oidc_client_secret") == "s3cret"
    end

    # THE safety property. Saving an issuer turns OIDC enforcement on for every route; a
    # bad one locks the operator out of the page that would fix it (fail-open reaches
    # break-glass only when break-glass is armed, else it is a 503). A config that cannot
    # work must be refused, not persisted.
    test "an unreachable issuer is refused rather than saved", %{conn: conn} do
      bypass = Bypass.open()
      Bypass.down(bypass)
      issuer = "http://localhost:#{bypass.port}"

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "authentication"})

      html =
        view
        |> form("#settings-form", oidc: %{"issuer" => issuer, "client_id" => "homelab"})
        |> render_submit()

      assert html =~ "Could not reach"
      assert Homelab.Settings.get("oidc_issuer") in [nil, ""]
      assert Homelab.Settings.get("oidc_client_id") in [nil, ""]
    end

    test "a blank secret keeps the stored one instead of wiping it", %{conn: conn} do
      bypass = Bypass.open()
      serve_discovery(bypass)
      issuer = "http://localhost:#{bypass.port}"

      Homelab.Settings.set("oidc_client_secret", "original", category: "auth", encrypt: true)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "authentication"})

      view
      |> form("#settings-form",
        oidc: %{"issuer" => issuer, "client_id" => "homelab", "client_secret" => ""}
      )
      |> render_submit()

      assert Homelab.Settings.get("oidc_client_secret") == "original"
    end

    # OIDC compares redirect URIs byte-for-byte, so the operator must register the exact
    # string the AuthController sends -- not a guess at what it might be.
    test "the panel shows the callback URL the app will actually send", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "authentication"})

      assert html =~ "/auth/oidc/callback"
      assert html =~ HomelabWeb.Endpoint.url()
    end
  end

  describe "section switching" do
    test "switch to authentication section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "authentication"})
      assert html =~ "Authentication"
      assert has_element?(view, "#oidc-settings input[name='oidc[issuer]']")
    end

    test "switch to infrastructure section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})
      assert has_element?(view, "#infra-docker-connection h2", "Docker connection")
      assert has_element?(view, "#infra-orchestrator", "Container orchestrator")
      assert has_element?(view, "#infra-gateway", "Reverse proxy")
    end

    test "switch to dns section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "dns"})
      assert html =~ "Domain Registrar" or html =~ "DNS"
    end

    test "switch to registries section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "registries"})
      assert html =~ "Registries"
      assert html =~ "GitHub Container Registry"
    end

    test "switch to users section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "users"})
      assert html =~ "Users"
    end

    test "the retired danger zone section falls to General, which holds Re-run Setup Wizard",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "danger_zone"})
      refute html =~ "Danger Zone"
      assert has_element?(view, "#settings-form input[name='general[instance_name]']")
      assert has_element?(view, "#settings-danger #rerun-setup-button")
    end
  end

  describe "save_general" do
    test "saves general settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      html =
        view
        |> form("#settings-form", %{
          "general" => %{
            "instance_name" => "Updated Lab",
            "base_domain" => "updated.test.local"
          }
        })
        |> render_submit()

      assert html =~ "General settings saved"
    end
  end

  describe "self-hosted registry section" do
    test "renders the registry section with operator instructions", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "registry"})

      assert html =~ "Self-hosted registry"
      assert html =~ "docker login registry."
      assert html =~ "registry-mirrors"
    end

    test "save_self_hosted_registry persists credentials and options", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "registry"})

      html =
        view
        |> form("#settings-form", %{
          "registry" => %{
            "username" => "bob",
            "password" => "s3cret",
            "host_ip" => "203.0.113.9",
            "mirror_enabled" => "true"
          }
        })
        |> render_submit()

      assert html =~ "Registry settings saved"
      assert Homelab.Settings.get("registry_username") == "bob"
      assert Homelab.Settings.get("registry_mirror_enabled") == "true"
    end

    test "enable_registry without credentials shows a validation flash", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "registry"})

      html = render_click(view, "enable_registry", %{})
      assert html =~ "Set a username and password"
      assert Homelab.Settings.get("registry_enabled") == "false"
    end

    test "disable_registry stops the registry", %{conn: conn} do
      prev_client = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

      on_exit(fn ->
        if prev_client,
          do: Application.put_env(:homelab, :docker_client, prev_client),
          else: Application.delete_env(:homelab, :docker_client)
      end)

      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, {:not_found, %{}}} end)
      stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "registry"})

      html = render_click(view, "disable_registry", %{})
      assert html =~ "Registry stopped"
    end
  end

  describe "save_registry" do
    test "saves GHCR registry settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "registries"})

      html =
        view
        |> form("#settings-form", %{
          "registry" => %{"ghcr_token" => "ghp_testtoken"}
        })
        |> render_submit()

      assert html =~ "Registry settings saved"
    end

    test "saves ECR registry settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "registries"})

      html =
        view
        |> form("#settings-form", %{
          "registry" => %{
            "ecr_access_key" => "AKIA123",
            "ecr_secret_key" => "secret123",
            "ecr_region" => "us-east-1"
          }
        })
        |> render_submit()

      assert html =~ "Registry settings saved"
    end

    test "saves Docker Hub registry settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "registries"})

      html =
        view
        |> form("#settings-form", %{
          "registry" => %{"docker_hub_token" => "dckr_token"}
        })
        |> render_submit()

      assert html =~ "Registry settings saved"
    end
  end

  describe "save_orchestrator" do
    test "saves orchestrator selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})
      html = render_click(view, "save_orchestrator", %{"driver" => "docker_engine"})
      assert html =~ "Orchestrator updated"
    end
  end

  describe "save_gateway" do
    test "saves gateway selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})
      html = render_click(view, "save_gateway", %{"driver" => "traefik"})
      assert html =~ "Gateway updated"
    end
  end

  describe "save_dns" do
    test "saves DNS settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "dns"})

      html =
        view
        |> form("#settings-form", %{
          "dns" => %{
            "registrar" => "",
            "public_dns_provider" => "",
            "internal_dns_provider" => "",
            "unifi_host" => "",
            "pihole_url" => "http://pihole.lan"
          }
        })
        |> render_submit()

      assert html =~ "DNS settings saved"
    end
  end

  describe "update_user_role" do
    test "updates user role to member", %{conn: conn, user: user} do
      # `user` is the only admin, and demoting the last one is now refused
      # (Accounts.update_user/2). Give the instance a second admin so this test
      # exercises role-changing rather than the last-admin guard.
      insert(:user, role: :admin)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "users"})

      html =
        render_click(view, "update_user_role", %{
          "user_id" => to_string(user.id),
          "role" => "member"
        })

      assert html =~ "User role updated"
    end

    # The handler answered every `{:error, changeset}` with "Failed to update role",
    # which is the failure mode `Homelab.ChangesetErrors` exists to fix: a refusal
    # nobody can read is indistinguishable from a broken feature.
    #
    # This matters most for the last-admin guard in `Accounts.update_user/2` — an
    # operator told only "Failed to update role" has no way to learn that the reason
    # is "this is the only administrator left". That guard lands on another branch, so
    # this drives the same path with the refusal the schema already produces: `:role`
    # is an `Ecto.Enum` of [:admin, :member], so any other value is rejected by cast
    # with an error on `:role`, exactly where the last-admin error will sit.
    test "a refused role change tells the operator why", %{conn: conn, user: user} do
      # Pre-creates the atom so the handler's String.to_existing_atom/1 resolves it and
      # the request reaches the changeset, which is the thing under test.
      _ = :moderator

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "users"})

      render_click(view, "update_user_role", %{
        "user_id" => to_string(user.id),
        "role" => "moderator"
      })

      assert has_element?(view, "#flash-error", "Role is invalid")

      refute has_element?(view, "#flash-error", "Failed to update role"),
             "the operator got a generic message instead of the changeset's reason"
    end

    test "handles non-existent user", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "users"})

      html =
        render_click(view, "update_user_role", %{
          "user_id" => "999999",
          "role" => "member"
        })

      assert html =~ "User not found"
    end
  end

  describe "rerun_setup" do
    # Clearing `setup_completed` is an authentication kill switch: RequireAuth lets every
    # request through while it is false, so the button turns login off for the whole
    # instance until the wizard is finished again.
    setup do
      Homelab.Settings.set("oidc_issuer", "https://auth.example.com")
      Homelab.Settings.set("oidc_client_id", "homelab")

      on_exit(fn ->
        Homelab.Settings.delete("oidc_issuer")
        Homelab.Settings.delete("oidc_client_id")
      end)

      :ok
    end

    test "an admin with OIDC configured clears setup and redirects to setup page",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "general"})
      render_click(view, "rerun_setup", %{})

      assert_redirect(view, ~p"/setup")
      refute Homelab.Settings.setup_completed?()
    end

    test "refuses when no OIDC provider is configured, leaving auth enforced",
         %{conn: conn} do
      Homelab.Settings.delete("oidc_issuer")
      Homelab.Settings.delete("oidc_client_id")

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "general"})
      render_click(view, "rerun_setup", %{})

      assert Homelab.Settings.setup_completed?(),
             "rerun_setup disabled authentication on an instance with no way to turn it back on"

      assert has_element?(view, "#flash-error")
    end

    test "refuses a non-admin", %{conn: _conn} do
      member = insert(:user, role: :member)
      conn = log_in_user(build_conn(), member)

      # `/settings` moved into `live_session :admin`, so `Plugs.RequireAdmin` refuses
      # before the LiveView mounts and a member cannot reach this handler at all. The
      # handler keeps its own `admin?/1` check as defence-in-depth for a future mount
      # outside that live_session — unreachable through the router, which is precisely
      # what defence-in-depth means, so the outer layer is what this asserts.
      assert {:error, {:redirect, %{to: "/", flash: %{"error" => reason}}}} =
               live(conn, ~p"/settings")

      assert reason =~ "administrators",
             "a refused member should be told why, not bounced silently"

      assert Homelab.Settings.setup_completed?(),
             "a member closed every page but setup for the whole instance"
    end

    test "the button says what it actually does before it does it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "general"})

      assert has_element?(view, "#rerun-setup-button[data-confirm]")
    end
  end

  describe "catalog section" do
    setup do
      on_exit(fn -> Homelab.Settings.evict("enabled_catalogs") end)
      :ok
    end

    test "lists every catalog source with os_bases enabled by default", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "catalog"})

      assert html =~ "OS bases"
      assert html =~ "Curated"
      assert html =~ "Hotio"
    end

    test "toggling a source persists the enabled list", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "catalog"})

      render_click(view, "toggle_catalog", %{"id" => "curated"})

      assert "curated" in Jason.decode!(Homelab.Settings.get("enabled_catalogs"))
    end
  end

  describe "orphan sweep controls" do
    setup do
      on_exit(fn -> Homelab.Settings.evict("reconciler_sweep_mode") end)
      :ok
    end

    test "renders the sweep-mode control defaulting to sever-only", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})

      assert html =~ "Orphan sweep"
      assert html =~ "Sever only"
      assert html =~ "Armed"
      assert html =~ "Paused"
    end

    test "save_sweep_mode persists a valid mode", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      render_click(view, "save_sweep_mode", %{"mode" => "armed"})
      assert Homelab.Settings.get("reconciler_sweep_mode") == "armed"
    end

    test "save_sweep_mode rejects an invalid mode", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      html = render_click(view, "save_sweep_mode", %{"mode" => "nonsense"})
      assert html =~ "Unknown sweep mode"
      assert Homelab.Settings.get("reconciler_sweep_mode", "sever_only") == "sever_only"
    end

    test "renders an empty orphan panel when the reconciler is not running", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})
      # No orphan rows, no crash — list_orphans/0 returns [] when not running.
      refute has_element?(view, "#orphans")
    end
  end

  describe "infrastructure section details" do
    test "shows Docker orchestrator option", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})
      assert html =~ "Docker"
    end

    test "shows Traefik gateway option", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})
      assert html =~ "Traefik"
    end

    test "save_storage_roots persists and takes effect immediately", %{conn: conn} do
      on_exit(fn ->
        Homelab.Settings.evict("adoption_root")
        Homelab.Settings.evict("managed_root")
        Application.delete_env(:homelab, :adoption_root)
        Application.delete_env(:homelab, :managed_root)
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      view
      |> form("#settings-form", %{
        "storage" => %{"adoption_root" => "/srv/appdata", "managed_root" => "/mnt/tank/managed"}
      })
      |> render_submit()

      # Persisted...
      assert Homelab.Settings.get("adoption_root") == "/srv/appdata"
      assert Homelab.Settings.get("managed_root") == "/mnt/tank/managed"

      # ...and the modules read the new values right away (cache-only lookup).
      assert Homelab.Deployments.AdoptionPolicy.adoption_root() == "/srv/appdata"
      assert Homelab.Deployments.PermanentHome.managed_root() == "/mnt/tank/managed"
    end
  end

  describe "users section" do
    test "shows user list with emails", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "users"})
      assert html =~ user.email
    end

    test "lists service accounts too, badged alongside the people", %{conn: conn, user: user} do
      insert(:user, sub: "service:mcp", email: "mcp@service.local", role: :service)

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "users"})

      assert html =~ user.email
      assert html =~ "mcp@service.local"
      assert html =~ "Service"
    end

    test "a machine's role select is disabled, a person's is not", %{conn: conn} do
      insert(:user, sub: "service:mcp", email: "mcp@service.local", role: :service)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "users"})

      assert has_element?(view, ~s|select[name="role"][disabled] option[value="service"]|)
      assert has_element?(view, ~s|select[name="role"]:not([disabled]) option[value="admin"]|)
    end

    test "service is never an option on a person's row", %{conn: conn} do
      insert(:user, sub: "service:mcp", email: "mcp@service.local", role: :service)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "users"})

      refute has_element?(view, ~s|select[name="role"]:not([disabled]) option[value="service"]|)
    end
  end

  # Every writer here used to be `if value != "", do: set` — which made blank mean
  # "leave alone" for fields where blank is a real choice. The "None" option on all
  # three provider selects did nothing, and no credential could be removed, both under a
  # "DNS settings saved!" flash.
  describe "clearing DNS settings" do
    setup %{conn: conn} do
      Homelab.Settings.set("public_dns_provider", "cloudflare")
      Homelab.Settings.set("registrar", "cloudflare")
      Homelab.Settings.set("cloudflare_api_token", "tok-123", encrypt: true)

      on_exit(fn ->
        Enum.each(
          ~w(public_dns_provider registrar cloudflare_api_token namecheap_use_sandbox),
          &Homelab.Settings.delete/1
        )
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "dns"})
      %{view: view}
    end

    test "choosing None actually stops the platform using that provider", %{view: view} do
      view
      |> form("#settings-form", %{"dns" => %{"public_dns_provider" => ""}})
      |> render_submit()

      assert Homelab.Settings.get("public_dns_provider") == nil
    end

    test "a provider that IS chosen is still stored, so clearing is not one-way", %{view: view} do
      view
      |> form("#settings-form", %{"dns" => %{"public_dns_provider" => ""}})
      |> render_submit()

      assert Homelab.Settings.get("public_dns_provider") == nil

      view
      |> form("#settings-form", %{"dns" => %{"public_dns_provider" => "cloudflare"}})
      |> render_submit()

      assert Homelab.Settings.get("public_dns_provider") == "cloudflare"
    end

    test "a blank SECRET means unchanged, because the field never renders its value", %{
      view: view
    } do
      html =
        view
        |> form("#settings-form", %{
          "dns" => %{"cloudflare_api_token" => "", "pihole_url" => "http://pihole.lan"}
        })
        |> render_submit()

      assert html =~ "DNS settings saved"
      assert Homelab.Settings.get("cloudflare_api_token") == "tok-123"
    end

    test "clear_setting is how a credential is actually removed", %{view: view} do
      render_click(view, "clear_setting", %{"key" => "cloudflare_api_token"})

      assert Homelab.Settings.get("cloudflare_api_token") == nil
    end

    test "a hidden checkbox is not written, so an unrelated save cannot flip it", %{view: view} do
      # An unchecked box posts nothing, and so does a box inside an `:if`-hidden section.
      # Writing "false" for both meant any DNS save made while the registrar was NOT
      # namecheap silently took a sandboxed registrar to the production API.
      Homelab.Settings.set("namecheap_use_sandbox", "true")

      html =
        view
        |> form("#settings-form", %{"dns" => %{"public_dns_provider" => ""}})
        |> render_submit()

      assert html =~ "DNS settings saved"
      assert Homelab.Settings.get("namecheap_use_sandbox") == "true"
    end

    test "the checkbox IS written when its section is on screen", %{view: view} do
      Homelab.Settings.set("namecheap_use_sandbox", "true")

      view
      |> form("#settings-form", %{"dns" => %{"registrar" => "namecheap"}})
      |> render_change()

      view
      |> form("#settings-form", %{"dns" => %{"namecheap_use_sandbox" => "false"}})
      |> render_submit()

      assert Homelab.Settings.get("namecheap_use_sandbox") == "false"
    end
  end

  # The form had no `phx-change`, so the `:if`-gated credential blocks never appeared
  # until after a save — the operator's first save set a registrar with no credentials
  # and was told it worked.
  describe "dns_selection_changed" do
    test "picking a registrar reveals its credential fields immediately", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "dns"})

      refute has_element?(view, ~s(input[name="dns[namecheap_api_user]"]))

      html =
        view
        |> form("#settings-form", %{"dns" => %{"registrar" => "namecheap"}})
        |> render_change()

      assert html =~ "dns[namecheap_api_user]"
      # ...and nothing was saved by merely looking at it.
      assert Homelab.Settings.get("registrar") == nil
    end
  end

  describe "save_dns with various provider configs" do
    test "saves DNS form with registrar selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "dns"})

      html =
        view
        |> form("#settings-form", %{
          "dns" => %{
            "registrar" => "cloudflare",
            "public_dns_provider" => "cloudflare",
            "internal_dns_provider" => ""
          }
        })
        |> render_submit()

      assert html =~ "DNS settings saved"
    end

    test "saves UniFi credentials via DNS form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "dns"})

      html =
        view
        |> form("#settings-form", %{
          "dns" => %{
            "registrar" => "",
            "public_dns_provider" => "",
            "internal_dns_provider" => "unifi",
            "unifi_host" => "https://192.168.1.1",
            "unifi_api_key" => "unifi_key_abc",
            "unifi_site" => "default",
            "unifi_api_version" => "new"
          }
        })
        |> render_submit()

      assert html =~ "DNS settings saved"
    end

    test "saves Pi-hole configuration via DNS form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "dns"})

      html =
        view
        |> form("#settings-form", %{
          "dns" => %{
            "registrar" => "",
            "public_dns_provider" => "",
            "internal_dns_provider" => "",
            "pihole_url" => "http://192.168.1.2:8053",
            "pihole_api_key" => "pihole_secret"
          }
        })
        |> render_submit()

      assert html =~ "DNS settings saved"
    end

    test "saves with Namecheap registrar selected", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "dns"})

      html =
        view
        |> form("#settings-form", %{
          "dns" => %{
            "registrar" => "namecheap",
            "public_dns_provider" => "",
            "internal_dns_provider" => ""
          }
        })
        |> render_submit()

      assert html =~ "DNS settings saved"
    end
  end

  describe "handle_params with invalid section" do
    test "invalid section defaults to general", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/settings?section=nonexistent")
      assert html =~ "General"
      assert has_element?(view, "#settings-instance input[name='general[instance_name]']")
      assert has_element?(view, "#settings-instance input[name='general[base_domain]']")
    end

    test "empty section defaults to general", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings?section=")
      assert html =~ "General"
    end
  end

  describe "save_registry with specific registry types" do
    test "saves GHCR with empty token does not crash", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "registries"})

      html =
        view
        |> form("#settings-form", %{
          "registry" => %{"ghcr_username" => "octocat", "ghcr_token" => ""}
        })
        |> render_submit()

      assert html =~ "Registry settings saved"
      assert Homelab.Settings.get("ghcr_username") == "octocat"
      assert Homelab.Settings.get("ghcr_token") == nil
    end

    test "saves GHCR with a token value", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "registries"})

      html =
        view
        |> form("#settings-form", %{
          "registry" => %{"ghcr_token" => "ghp_test_token_value"}
        })
        |> render_submit()

      assert html =~ "Registry settings saved"
    end

    test "saves ECR with partial credentials", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "registries"})

      html =
        view
        |> form("#settings-form", %{
          "registry" => %{
            "ecr_access_key" => "AKIA_PARTIAL",
            "ecr_secret_key" => "",
            "ecr_region" => "eu-west-1"
          }
        })
        |> render_submit()

      assert html =~ "Registry settings saved"
    end
  end

  describe "import section" do
    test "renders the import section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "import"})

      assert html =~ "Import existing stack"
      assert html =~ "Discover"
    end

    test "shows an error when discovery cannot reach the daemon", %{conn: conn} do
      Homelab.StackDaemon.put_env(:docker_client, Homelab.Docker.UnavailableClient)
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "import"})

      html = render_click(view, "run_discovery", %{})
      assert html =~ "Discovery failed"
    end

    test "discovers an in-scope service and previews its migration plan", %{conn: conn} do
      prev = Application.get_env(:homelab, :docker_client)
      prev_root = Application.get_env(:homelab, :adoption_root)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      Application.put_env(:homelab, :adoption_root, "/srv/homelab")
      Homelab.Settings.evict("adoption_root")

      on_exit(fn ->
        restore_docker_client(prev)
        Homelab.Settings.evict("adoption_root")

        if prev_root,
          do: Application.put_env(:homelab, :adoption_root, prev_root),
          else: Application.delete_env(:homelab, :adoption_root)
      end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        # The Import section also asks whether anything is stranded on a Swarm service.
        "/services", _opts ->
          {:ok, []}

        "/containers/json?all=true", _opts ->
          {:ok, [%{"Id" => "abc123"}]}

        "/containers/abc123/json", _opts ->
          {:ok,
           %{
             "Id" => "abc123",
             "Name" => "/homelab-postgres",
             "Config" => %{"Image" => "postgres:16.2", "User" => "999:999"},
             "HostConfig" => %{"RestartPolicy" => %{"Name" => "always"}},
             "State" => %{"Status" => "running"},
             "Mounts" => [
               %{
                 "Type" => "bind",
                 "Source" => "/srv/homelab/appdata/pg",
                 "Destination" => "/var/lib/postgresql/data",
                 "RW" => true
               }
             ]
           }}
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "import"})

      html = render_click(view, "run_discovery", %{})
      assert html =~ "homelab-postgres"
      assert html =~ "preserve"

      html = render_click(view, "preview_plan", %{})
      assert has_element?(view, "#import-plan-steps td", "1 · Copy, stack stays up")
      assert html =~ "backup_verify"
      assert html =~ "adopt_container"
    end

    test "apply_import creates a deployment + release and shows the started panel", %{conn: conn} do
      tenant = insert(:tenant)

      prev = Application.get_env(:homelab, :docker_client)
      prev_root = Application.get_env(:homelab, :adoption_root)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      Application.put_env(:homelab, :adoption_root, "/srv/appdata")
      Homelab.Settings.evict("adoption_root")

      on_exit(fn ->
        restore_docker_client(prev)
        Homelab.Settings.evict("adoption_root")

        if prev_root,
          do: Application.put_env(:homelab, :adoption_root, prev_root),
          else: Application.delete_env(:homelab, :adoption_root)
      end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        # The Import section also asks whether anything is stranded on a Swarm service.
        "/services", _opts ->
          {:ok, []}

        "/containers/json?all=true", _opts ->
          {:ok, [%{"Id" => "abc123"}]}

        "/containers/abc123/json", _opts ->
          {:ok,
           %{
             "Id" => "abc123",
             "Name" => "/homelab-postgres",
             "Config" => %{"Image" => "postgres:16.2", "User" => "999:999"},
             "HostConfig" => %{"RestartPolicy" => %{"Name" => "always"}},
             "State" => %{"Status" => "running"},
             "Mounts" => [
               %{
                 "Type" => "bind",
                 "Source" => "/srv/appdata/pg",
                 "Destination" => "/var/lib/postgresql/data",
                 "RW" => true
               }
             ]
           }}
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "import"})
      render_click(view, "run_discovery", %{})
      render_click(view, "preview_plan", %{})
      # Driven through the rendered form, NOT by pushing the event with hand-built
      # params. The select had no ancestor form, so LiveView threw
      # "form events require the input to be inside a form" in the browser and the
      # event never reached the server — every import landed in whichever space was
      # first, regardless of what the operator chose. Pushing the event directly
      # bypasses exactly the part that was broken, which is why this test passed
      # throughout.
      view
      |> element("#import-tenant-form")
      |> render_change(%{"tenant_id" => to_string(tenant.id)})

      html = render_click(view, "apply_import", %{})
      assert html =~ "Import started"

      deployment = Homelab.Repo.get_by(Homelab.Deployments.Deployment, tenant_id: tenant.id)
      assert deployment
      assert deployment.status == :pending
      assert Homelab.Deployments.Releases.get_active_release(deployment.id)
    end
  end

  describe "import preview: a failed run is not a fresh candidate" do
    alias Homelab.Deployments.Deployment
    alias Homelab.Deployments.Releases

    setup do
      prev = Application.get_env(:homelab, :docker_client)
      prev_root = Application.get_env(:homelab, :adoption_root)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      Application.put_env(:homelab, :adoption_root, "/srv/appdata")
      Homelab.Settings.evict("adoption_root")

      on_exit(fn ->
        restore_docker_client(prev)
        Homelab.Settings.evict("adoption_root")

        if prev_root,
          do: Application.put_env(:homelab, :adoption_root, prev_root),
          else: Application.delete_env(:homelab, :adoption_root)
      end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts ->
          {:ok, []}

        "/containers/json?all=true", _opts ->
          {:ok, [%{"Id" => "abc123"}]}

        "/containers/abc123/json", _opts ->
          {:ok,
           %{
             "Id" => "abc123",
             "Name" => "/homelab-postgres",
             "Config" => %{"Image" => "postgres:16.2", "User" => "999:999"},
             "HostConfig" => %{"RestartPolicy" => %{"Name" => "always"}},
             "State" => %{"Status" => "running"},
             "Mounts" => [
               %{
                 "Type" => "bind",
                 "Source" => "/srv/appdata/pg",
                 "Destination" => "/var/lib/postgresql/data",
                 "RW" => true
               }
             ]
           }}
      end)

      :ok
    end

    # The residue a failed import leaves: an adopted template and a :pending deployment,
    # while the ORIGINAL container is untouched and carries no `homelab.managed` label —
    # so discovery offers it again exactly as if nothing had happened.
    defp previous_attempt(space) do
      template =
        insert(:app_template,
          slug: "adopted-homelab-postgres",
          name: "homelab-postgres",
          source: "adopted",
          source_id: "homelab-postgres"
        )

      {:ok, deployment} =
        Homelab.Deployments.create_deployment(%{
          tenant_id: space.id,
          app_template_id: template.id,
          status: :pending
        })

      deployment
    end

    test "a service with a deployment reads as already imported, with retry framing",
         %{conn: conn} do
      space = insert(:tenant, name: "Home Lab")
      deployment = previous_attempt(space)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "import"})
      html = render_click(view, "run_discovery", %{})

      assert html =~ "Already imported into Home Lab"
      assert html =~ "#{deployment.id}"
      assert html =~ "retry"
      # And it is NOT pre-selected: applying a retry must be a decision, not the default.
      assert has_element?(view, "#import-service-homelab-postgres[aria-checked='false']")
      refute has_element?(view, "#import-service-homelab-postgres[aria-checked='true']")
    end

    test "a service with no deployment stays an ordinary candidate", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "import"})
      html = render_click(view, "run_discovery", %{})

      assert html =~ "homelab-postgres"
      refute html =~ "Already imported into"
    end

    # `ensure_no_active_release/1` refuses to plan while a release is active. A release
    # stuck mid-compensation stays active forever, so that service could never be
    # re-imported and there was no UI to clear it.
    test "a wedged release is surfaced with an abandon control that names what it spares",
         %{conn: conn} do
      space = insert(:tenant, name: "Home Lab")
      deployment = previous_attempt(space)
      {:ok, release} = Releases.plan_release(deployment, [%{type: :app_container}])
      {:ok, release} = Releases.transition_release(release, :rolling_back, [:planning])

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "import"})
      html = render_click(view, "run_discovery", %{})

      assert html =~ "Abandon release ##{release.id}"
      # The confirmation is part of the fix: it must say what survives.
      assert html =~ "no container is stopped, started or removed"
      assert html =~ "no volume,"

      html = render_click(view, "abandon_release", %{"id" => to_string(release.id)})
      assert html =~ "Nothing on the host was touched"

      assert Releases.get_active_release(deployment.id) == nil
      assert Homelab.Repo.get!(Homelab.Deployments.Release, release.id).status == :failed
      # The deployment itself is untouched — abandoning a release is not a teardown.
      assert Homelab.Repo.get!(Deployment, deployment.id).status == :pending
    end

    # docs/operations.md: a fix stops the damage and never rewrites existing rows.
    test "stranded pending imports are listed read-only and never deleted", %{conn: conn} do
      space = insert(:tenant, name: "Wrong Space")
      deployment = previous_attempt(space)

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "import"})

      assert html =~ "import(s) that never finished"
      assert html =~ "adopted-homelab-postgres"
      assert html =~ "Wrong Space"

      # Read-only: rendering the list changed nothing.
      assert Homelab.Repo.get(Deployment, deployment.id)
    end
  end

  describe "infrastructure: swarm cluster panel" do
    setup do
      # The LiveView runs in its own process, so the process-scoped :docker_client
      # override does not reach it — route the mock through app env instead, the way
      # the import tests above do.
      prev = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      on_exit(fn -> restore_docker_client(prev) end)
      :ok
    end

    defp select_swarm_orchestrator do
      stub(Homelab.Mocks.Orchestrator, :driver_id, fn -> "docker_swarm" end)
    end

    defp swarm_spec do
      %{
        "Name" => "default",
        "Labels" => %{},
        "Orchestration" => %{"TaskHistoryRetentionLimit" => 5},
        "Raft" => %{
          "ElectionTick" => 10,
          "HeartbeatTick" => 1,
          "SnapshotInterval" => 10_000,
          "LogEntriesForSlowFollowers" => 500
        },
        "Dispatcher" => %{"HeartbeatPeriod" => 5_000_000_000},
        "CAConfig" => %{"NodeCertExpiry" => 7_776_000_000_000_000},
        "EncryptionConfig" => %{"AutoLockManagers" => false},
        "TaskDefaults" => %{}
      }
    end

    defp active_swarm_info do
      %{
        "ServerVersion" => "26.1.4",
        "Swarm" => %{
          "LocalNodeState" => "active",
          "ControlAvailable" => true,
          "NodeID" => "node-1",
          "Nodes" => 3,
          "Managers" => 1
        }
      }
    end

    defp stub_active_swarm do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _ ->
          {:ok, active_swarm_info()}

        "/swarm", _ ->
          {:ok,
           %{
             "ID" => "swarm-abc",
             "CreatedAt" => "2024-03-01T10:00:00.000000000Z",
             "UpdatedAt" => "2024-06-01T12:30:00.000000000Z",
             "Version" => %{"Index" => 42},
             "Spec" => swarm_spec()
           }}

        "/version", _ ->
          {:ok, %{"Version" => "26.1.4"}}

        _, _ ->
          {:error, {:not_found, %{}}}
      end)
    end

    test "renders cluster facts, editable levers and their explanations", %{conn: conn} do
      select_swarm_orchestrator()
      stub_active_swarm()

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})

      assert html =~ "Swarm cluster"
      # Read-only cluster facts.
      assert html =~ "Nodes"
      assert html =~ "Managers"
      assert html =~ "swarm-abc"
      assert html =~ "26.1.4"

      # Editable levers, in human units rather than the API's nanoseconds.
      assert html =~ "Task history retention limit"
      assert html =~ "Agent heartbeat period"
      assert html =~ "Node certificate expiry"
      assert has_element?(view, "input[name='swarm[dispatcher_heartbeat_seconds]'][value='5']")
      assert has_element?(view, "input[name='swarm[node_cert_expiry_days]'][value='90']")

      # A bare label is a failure — every lever must say what it does.
      assert html =~ "docker service ps"
      assert html =~ "Docker&#39;s default: 5"
    end

    test "shows the dangerous levers read-only, with the reason they are not editable",
         %{conn: conn} do
      select_swarm_orchestrator()
      stub_active_swarm()

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})

      assert html =~ "Not editable here"
      assert html =~ "Auto-lock managers"
      assert html =~ "unrecoverable"
      assert html =~ "Raft election tick"

      # The danger is explained, not offered: no input exists for either of them.
      refute has_element?(view, "input[name='swarm[auto_lock_managers]']")
      refute has_element?(view, "input[name='swarm[election_tick]']")
    end

    test "saving valid values posts the full merged spec back to the daemon", %{conn: conn} do
      select_swarm_orchestrator()
      stub_active_swarm()

      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _ ->
        send(test_pid, {:swarm_update, path, body})
        {:ok, %{}}
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      html =
        view
        |> form("#settings-form", %{
          "swarm" => %{
            "task_history_retention_limit" => "25",
            "dispatcher_heartbeat_seconds" => "10",
            "node_cert_expiry_days" => "30"
          }
        })
        |> render_submit()

      assert html =~ "Swarm cluster settings saved"

      assert_received {:swarm_update, path, body}
      assert path =~ "version=42"
      assert get_in(body, ["Orchestration", "TaskHistoryRetentionLimit"]) == 25
      assert get_in(body, ["Dispatcher", "HeartbeatPeriod"]) == 10_000_000_000
      # The fields we never touch are still in the posted spec.
      assert get_in(body, ["Raft", "ElectionTick"]) == 10
      assert Map.has_key?(body, "EncryptionConfig")
    end

    test "an out-of-range value shows a field error and writes nothing", %{conn: conn} do
      select_swarm_orchestrator()
      stub_active_swarm()

      stub(Homelab.Mocks.DockerClient, :post, fn _, _, _ ->
        flunk("a rejected value must never reach the daemon")
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      html =
        view
        |> form("#settings-form", %{
          "swarm" => %{
            "task_history_retention_limit" => "999999",
            "dispatcher_heartbeat_seconds" => "10",
            "node_cert_expiry_days" => "30"
          }
        })
        |> render_submit()

      assert html =~ "must be between 0 and 1000"
      assert html =~ "Nothing was changed"
    end

    test "explains itself instead of crashing when the node is not in a swarm", %{conn: conn} do
      select_swarm_orchestrator()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _ ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive", "ControlAvailable" => false}}}

        "/version", _ ->
          {:ok, %{"Version" => "26.1.4"}}

        _, _ ->
          {:error, {:not_found, %{}}}
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})

      assert html =~ "This node is not in a swarm"
      assert html =~ "docker swarm init"
      refute has_element?(view, "#swarm-settings")
    end

    test "says the node is a worker when it cannot read the cluster spec", %{conn: conn} do
      select_swarm_orchestrator()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _ ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => false}}}

        "/version", _ ->
          {:ok, %{"Version" => "26.1.4"}}

        _, _ ->
          {:error, {:not_found, %{}}}
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})

      assert html =~ "This node is a worker"
      refute has_element?(view, "#swarm-settings")
    end
  end

  describe "infrastructure: docker engine panel" do
    setup do
      prev = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      on_exit(fn -> restore_docker_client(prev) end)
      :ok
    end

    test "shows read-only daemon facts and points at daemon.json for the real levers",
         %{conn: conn} do
      stub(Homelab.Mocks.Orchestrator, :driver_id, fn -> "docker_engine" end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _ ->
          {:ok,
           %{
             "ServerVersion" => "26.1.4",
             "Driver" => "overlay2",
             "CgroupDriver" => "systemd",
             "CgroupVersion" => "2",
             "LoggingDriver" => "json-file",
             "LiveRestoreEnabled" => false,
             "DockerRootDir" => "/var/lib/docker",
             "NCPU" => 8,
             "MemTotal" => 33_567_182_848,
             "Containers" => 12,
             "ContainersRunning" => 9,
             "Images" => 30,
             "OperatingSystem" => "Debian GNU/Linux 12",
             "Warnings" => ["WARNING: No swap limit support"],
             "Swarm" => %{"LocalNodeState" => "inactive"}
           }}

        "/version", _ ->
          {:ok, %{"Version" => "26.1.4"}}

        _, _ ->
          {:error, {:not_found, %{}}}
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})

      assert html =~ "Docker Engine daemon"
      assert html =~ "overlay2"
      assert html =~ "systemd"
      assert html =~ "31.3 GB"
      assert html =~ "Debian GNU/Linux 12"
      assert html =~ "No swap limit support"

      # Honesty: no fabricated editable settings, and it says where the real ones live.
      assert html =~ "daemon.json"
      assert has_element?(view, "#daemon-live-restore-state", "Off")
      refute has_element?(view, "#swarm-settings")
      refute html =~ "Swarm cluster"
    end

    test "renders an error panel rather than crashing when the daemon is unreachable",
         %{conn: conn} do
      stub(Homelab.Mocks.Orchestrator, :driver_id, fn -> "docker_engine" end)

      stub(Homelab.Mocks.DockerClient, :get, fn _, _ ->
        {:error, {:connection_error, :econnrefused}}
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})

      assert html =~ "Could not read the daemon"
      assert html =~ "econnrefused"
    end
  end

  describe "backups section" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "hiab-settings-keys-#{System.unique_integer([:positive])}")

      prev = System.get_env("HOMELAB_SECRETS_DIR")
      System.put_env("HOMELAB_SECRETS_DIR", dir)

      on_exit(fn ->
        if prev,
          do: System.put_env("HOMELAB_SECRETS_DIR", prev),
          else: System.delete_env("HOMELAB_SECRETS_DIR")

        Homelab.Settings.evict("backup_recovery_key_escrowed")
        File.rm_rf(dir)
      end)

      :ok
    end

    test "offers to generate a key when none exists", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "backups"})

      assert has_element?(view, "#generate-recovery-key")
      refute has_element?(view, "#reveal-recovery-key")
    end

    test "generating a key reveals it immediately so it can be escrowed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "backups"})

      render_click(view, "generate_recovery_key")

      assert has_element?(view, "#recovery-key-value")
      assert has_element?(view, "#confirm-recovery-key-escrow")

      {:ok, generated} = Homelab.Backups.Keys.read()
      assert revealed_key_html(view) =~ Homelab.Backups.Keys.format(generated)
    end

    # Opening the page must not mint a key, and must never print one unasked.
    test "does not reveal or create a key on a plain visit", %{conn: conn} do
      Homelab.Backups.Keys.ensure!()

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "backups"})

      refute has_element?(view, "#recovery-key-value")
      assert has_element?(view, "#reveal-recovery-key")
    end

    test "reveal shows the stored key, hide puts it away", %{conn: conn} do
      key = Homelab.Backups.Keys.ensure!()

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "backups"})

      render_click(view, "reveal_recovery_key")
      assert revealed_key_html(view) =~ Homelab.Backups.Keys.format(key)

      render_click(view, "hide_recovery_key")
      refute has_element?(view, "#recovery-key-value")
    end

    test "confirming escrow records it and hides the key", %{conn: conn} do
      Homelab.Backups.Keys.ensure!()

      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "backups"})
      render_click(view, "reveal_recovery_key")

      render_click(view, "confirm_recovery_key_escrow")

      assert Homelab.Backups.Keys.escrowed?()
      refute has_element?(view, "#recovery-key-value")
      refute has_element?(view, "#confirm-recovery-key-escrow")
    end

    test "shows the fingerprint without showing the key", %{conn: conn} do
      key = Homelab.Backups.Keys.ensure!()

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "backups"})

      assert html =~ Homelab.Backups.Keys.fingerprint_of(key)
      refute html =~ Homelab.Backups.Keys.format(key)
    end

    # Submitted through the rendered form, so a field the page names differently from
    # what the handler reads fails here rather than on the operator's screen.
    test "saving a local-disk destination configures it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "backups"})

      view
      |> form("#settings-form", %{
        "target" => %{"root" => "/media/backups", "compression" => "none"}
      })
      |> render_submit()

      assert {:ok, LocalDisk, %{root: "/media/backups"}} = TargetConfig.resolve()
      assert TargetConfig.compression() == :none
      assert has_element?(view, "#backup-target-status", "Local disk")
      assert has_element?(view, "#settings-form input[value='/media/backups']")
    end

    test "saving an S3 destination configures it, secret included", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "backups"})
      render_click(view, "select_backup_target_kind", %{"kind" => "s3"})

      view
      |> form("#settings-form", %{
        "target" => %{
          "s3_endpoint" => "https://s3.example.test",
          "s3_bucket" => "homelab",
          "s3_region" => "eu-west-1",
          "s3_access_key_id" => "AKIDEXAMPLE",
          "s3_secret_access_key" => "s3cr3t"
        }
      })
      |> render_submit()

      assert {:ok, S3,
              %{
                endpoint: "https://s3.example.test",
                bucket: "homelab",
                region: "eu-west-1",
                access_key_id: "AKIDEXAMPLE",
                secret_access_key: "s3cr3t"
              }} = TargetConfig.resolve()

      refute render(view) =~ "s3cr3t"
    end

    test "escrow state is reported, not implied", %{conn: conn} do
      Homelab.Backups.Keys.ensure!()

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "backups"})
      assert html =~ "Not yet stored"

      Homelab.Backups.Keys.mark_escrowed()
      html = render_click(view, "switch_section", %{"section" => "backups"})
      assert html =~ "Stored off this machine"
    end
  end

  defp revealed_key_html(view), do: view |> element("#recovery-key-value") |> render()

  defp restore_docker_client(nil), do: Application.delete_env(:homelab, :docker_client)
  defp restore_docker_client(val), do: Application.put_env(:homelab, :docker_client, val)
end
