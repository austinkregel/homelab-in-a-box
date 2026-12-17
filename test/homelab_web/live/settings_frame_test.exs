defmodule HomelabWeb.SettingsFrameTest do
  # The frame every Settings section renders in: the page header, the grouped sub-nav, and
  # the one save bar that collects a section's unsaved edits and saves them with one
  # submit of `#settings-form`.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Backups.TargetConfig
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.Services.Reconciler
  alias Homelab.Settings
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  @touched ~w(instance_name base_domain wildcard_domains forward_auth_address oidc_issuer
    oidc_client_id oidc_client_secret adoption_root managed_root pihole_url acme_dns_api_token
    registry_username ghcr_username ghcr_token reconciler_sweep_mode)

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

    prev_secrets = System.get_env("HOMELAB_SECRETS_DIR")

    dir =
      Path.join(System.tmp_dir!(), "hiab-settings-frame-#{System.unique_integer([:positive])}")

    System.put_env("HOMELAB_SECRETS_DIR", dir)

    Settings.set("instance_name", "Test Lab")
    Settings.set("base_domain", "lab.test.local")

    on_exit(fn ->
      if prev_secrets,
        do: System.put_env("HOMELAB_SECRETS_DIR", prev_secrets),
        else: System.delete_env("HOMELAB_SECRETS_DIR")

      File.rm_rf(dir)
      Enum.each(@touched, &Settings.evict/1)
      backup_keys() |> Enum.each(&Settings.evict/1)
      Application.delete_env(:homelab, :adoption_root)
      Application.delete_env(:homelab, :managed_root)
    end)

    :ok
  end

  describe "page header" do
    # The header shows the domain the app deploys under, `Config.base_domain/0`, and the
    # version of the running release.
    test "is titled Settings, with the base domain in mono and the HIAB version", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      assert has_element?(view, "#settings-header h1", "Settings")
      assert has_element?(view, "#settings-header .hl-mono", Homelab.Config.base_domain())

      version = to_string(Application.spec(:homelab, :vsn))
      assert version != ""
      assert has_element?(view, "#settings-header", "HIAB v#{version}")

      assert_frame_clean(view)
    end

    test "shows the new base domain once General saves it", %{conn: conn} do
      # An app-env base domain outranks the setting General writes; without one, the
      # setting is what the app uses.
      prev = Application.get_env(:homelab, :base_domain)
      Application.delete_env(:homelab, :base_domain)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:homelab, :base_domain, prev),
          else: Application.delete_env(:homelab, :base_domain)
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, "#settings-header .hl-mono", "lab.test.local")

      view
      |> form("#settings-form", general: %{"base_domain" => "home.example.test"})
      |> render_submit()

      assert has_element?(view, "#settings-header .hl-mono", "home.example.test")
      assert_frame_clean(view)
    end
  end

  describe "sub-nav" do
    test "lists four groups with their sections, General selected", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      groups =
        view
        |> element("#settings-nav")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(".hl-caps")
        |> Enum.map(&LazyHTML.text/1)
        |> Enum.map(&String.trim/1)

      assert groups == ["Instance", "Images", "Data", "Access"]

      for id <-
            ~w(general authentication infrastructure dns registry registries catalog backups import users) do
        assert has_element?(view, "#settings-nav-#{id}[phx-click='switch_section']")
      end

      assert has_element?(view, "#settings-nav-general[aria-current='page']")
      assert selected_nav(view) == ["settings-nav-general"]
      refute has_element?(view, "#settings-nav .hl-icon")
      assert_frame_clean(view)
    end

    test "clicking an item selects it and shows its section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      view |> element("#settings-nav-dns") |> render_click()

      assert_patch(view, ~p"/settings?section=dns")
      assert selected_nav(view) == ["settings-nav-dns"]
      assert has_element?(view, "#settings-form select[name='dns[registrar]']")
      assert_frame_clean(view)
    end

    test "has no Danger Zone", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      refute has_element?(view, "#settings-nav-danger_zone")
      refute has_element?(view, "#settings-nav", "Danger Zone")
    end

    test "the retired danger_zone section falls to General", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=danger_zone")

      assert selected_nav(view) == ["settings-nav-general"]
      assert has_element?(view, "#settings-form input[name='general[instance_name]']")
      assert_frame_clean(view)
    end
  end

  describe "what the Danger Zone held" do
    test "Run the setup wizard again is on General and still works", %{conn: conn} do
      Settings.set("oidc_issuer", "https://auth.example.com")
      Settings.set("oidc_client_id", "homelab")

      {:ok, view, _html} = live(conn, ~p"/settings")

      view |> element("#rerun-setup-button") |> render_click()

      assert_redirect(view, ~p"/setup")
      refute Settings.setup_completed?()
    end

    test "Disable HTTPS enforcement is on General while enforced, and clears it",
         %{conn: conn} do
      Settings.set(Homelab.Infrastructure.tls_enforced_setting(), "true")
      on_exit(fn -> Settings.evict(Homelab.Infrastructure.tls_enforced_setting()) end)

      {:ok, view, _html} = live(conn, ~p"/settings")

      view |> element("#disable-tls-enforcement") |> render_click()

      refute Homelab.Infrastructure.tls_enforced?()
      refute has_element?(view, "#disable-tls-enforcement")
      refute has_element?(view, "#settings-savebar")
    end

    test "the sweep mode is on Infrastructure, saves at once and is not a pending change",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      render_click(view, "switch_section", %{"section" => "infrastructure"})

      view
      |> element("button[phx-click='save_sweep_mode'][phx-value-mode='paused']")
      |> render_click()

      assert Settings.get("reconciler_sweep_mode") == "paused"
      assert has_element?(view, "#sweep-mode-paused[aria-pressed='true']")
      refute has_element?(view, "#settings-form button[phx-click='save_sweep_mode']")
      refute has_element?(view, "#settings-savebar")
    end

    test "the orphan table is on Infrastructure and Remove removes the container",
         %{conn: conn} do
      test_pid = self()

      orphan = %{
        id: "rogue1",
        name: "rogue1",
        state: :running,
        health: :none,
        replicas: 1,
        image: "testapp:latest",
        labels: %{
          "homelab.managed" => "true",
          "homelab.tenant" => "acme",
          "homelab.app" => "ghost"
        }
      }

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [orphan]} end)
      |> stub(:publish, fn _id, _network -> :ok end)
      |> stub(:unpublish, fn _id, _network -> :ok end)
      |> stub(:undeploy, fn id ->
        send(test_pid, {:undeployed, id})
        :ok
      end)

      start_supervised!({Reconciler, interval: :manual})
      :ok = Reconciler.sync_now()

      {:ok, view, _html} = live(conn, ~p"/settings")
      html = render_click(view, "switch_section", %{"section" => "infrastructure"})
      assert html =~ "rogue1"

      view
      |> element("button[phx-click='remove_orphan'][phx-value-id='rogue1']")
      |> render_click()

      assert_receive {:undeployed, "rogue1"}, 2_000
      assert has_element?(view, "#flash-info", "Orphaned container removed.")
      refute has_element?(view, "button[phx-click='remove_orphan']")
    end
  end

  describe "the save bar" do
    test "holds Discard and a Save that submits the settings form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      refute has_element?(view, "#settings-savebar")

      edit(view, "general", "instance_name", "Edited Lab")

      assert has_element?(
               view,
               "#settings-savebar #settings-discard[phx-click='discard_settings']"
             )

      assert has_element?(
               view,
               "#settings-savebar #settings-save[type='submit'][form='settings-form']"
             )

      assert has_element?(view, "#settings-form[phx-change='settings_change']")
      assert has_element?(view, "#settings-form[phx-submit='save_settings']")
      assert_frame_clean(view)
    end

    test "counts and names every edited field", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      view
      |> form("#settings-form",
        general: %{"instance_name" => "Edited Lab", "base_domain" => "edited.test"}
      )
      |> render_change()

      assert has_element?(view, "#settings-savebar", "2 unsaved changes")
      assert has_element?(view, "#settings-savebar", "Instance name, Base domain")
    end

    test "an edit put back to the saved value is no longer a change", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      edit(view, "general", "instance_name", "Edited Lab")
      assert has_element?(view, "#settings-savebar")

      edit(view, "general", "instance_name", "Test Lab")
      refute has_element?(view, "#settings-savebar")
    end
  end

  # One row per section with a settings form: the field edited, the label the bar names it
  # by, a new value, and how to read the saved value back.
  @fields [
    {"general", "general", "instance_name", "Instance name", "Edited Lab",
     {:setting, "instance_name"}},
    {"authentication", "forward_auth", "forward_auth_address", "Forward auth address",
     "http://authelia:9091/api/verify", {:setting, "forward_auth_address"}},
    {"infrastructure", "storage", "managed_root", "Managed root", "/mnt/frame/managed",
     {:setting, "managed_root"}},
    {"dns", "dns", "pihole_url", "Pi-hole URL", "http://pihole.lan", {:setting, "pihole_url"}},
    {"registry", "registry", "username", "Username", "bob", {:setting, "registry_username"}},
    {"registries", "registry", "ghcr_username", "GitHub username", "octocat",
     {:setting, "ghcr_username"}},
    {"backups", "target", "root", "Backup root", "/media/frame-backups", :backup_root}
  ]

  for {section, ns, key, label, value, saved} <- @fields do
    describe "#{section} section" do
      test "an edit shows the bar naming \"#{label}\"", %{conn: conn} do
        view = open(conn, unquote(section))

        edit(view, unquote(ns), unquote(key), unquote(value))

        assert has_element?(view, "#settings-savebar", "1 unsaved change")
        assert has_element?(view, "#settings-savebar", unquote(label))
        assert field_value(view, unquote(ns), unquote(key)) == unquote(value)
        assert_frame_clean(view)
      end

      test "Discard restores the saved value and hides the bar", %{conn: conn} do
        view = open(conn, unquote(section))
        before = field_value(view, unquote(ns), unquote(key))

        edit(view, unquote(ns), unquote(key), unquote(value))
        view |> element("#settings-discard") |> render_click()

        refute has_element?(view, "#settings-savebar")
        assert field_value(view, unquote(ns), unquote(key)) == before
        refute read_saved(unquote(Macro.escape(saved))) == unquote(value)
      end

      test "Save persists the edit and hides the bar", %{conn: conn} do
        view = open(conn, unquote(section))

        edit(view, unquote(ns), unquote(key), unquote(value))
        view |> form("#settings-form") |> render_submit()

        assert read_saved(unquote(Macro.escape(saved))) == unquote(value)
        refute has_element?(view, "#settings-savebar")
        assert field_value(view, unquote(ns), unquote(key)) == unquote(value)
        assert_frame_clean(view)
      end
    end
  end

  describe "sections with nothing to edit" do
    for section <- ~w(catalog users) do
      test "#{section} has no settings form", %{conn: conn} do
        view = open(conn, unquote(section))

        refute has_element?(view, "#settings-form")
        refute has_element?(view, "#settings-savebar")
        assert_frame_clean(view)
      end
    end
  end

  describe "storage roots" do
    test "Import shows them read-only, linked to Infrastructure, without daisyUI",
         %{conn: conn} do
      view = open(conn, "import")

      refute has_element?(view, "#settings-form")
      refute has_element?(view, "#import-roots input")
      assert has_element?(view, "#import-roots-edit[href='/settings?section=infrastructure']")
      assert DaisyClasses.find(view |> element("#import-roots") |> render()) == []

      view |> element("#import-roots-edit") |> render_click()
      assert_patch(view, ~p"/settings?section=infrastructure")
      assert has_element?(view, "#settings-form input[name='storage[adoption_root]']")
      assert has_element?(view, "#settings-form input[name='storage[managed_root]']")
    end
  end

  describe "saving more than one group" do
    setup do
      bypass = Bypass.open()
      %{bypass: bypass, issuer: "http://localhost:#{bypass.port}"}
    end

    test "OIDC and forward auth save in one submit", %{conn: conn, bypass: bypass, issuer: issuer} do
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

      view = open(conn, "authentication")

      view
      |> form("#settings-form",
        oidc: %{"issuer" => issuer, "client_id" => "homelab"},
        forward_auth: %{"forward_auth_address" => "http://authelia:9091/api/verify"}
      )
      |> render_change()

      assert has_element?(
               view,
               "#settings-savebar",
               "Issuer URL, Client ID, Forward auth address"
             )

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("oidc_issuer") == issuer
      assert Settings.get("oidc_client_id") == "homelab"
      assert Settings.get("forward_auth_address") == "http://authelia:9091/api/verify"
      assert has_element?(view, "#flash-info", "OIDC settings saved.")
      assert has_element?(view, "#flash-info", "Forward-auth endpoint saved.")
      refute has_element?(view, "#settings-savebar")
    end

    test "a failing group keeps its error and its fields in the bar; the other saves",
         %{conn: conn, bypass: bypass, issuer: issuer} do
      Bypass.down(bypass)

      view = open(conn, "authentication")

      view
      |> form("#settings-form",
        oidc: %{"issuer" => issuer, "client_id" => "homelab"},
        forward_auth: %{"forward_auth_address" => "http://authelia:9091/api/verify"}
      )
      |> render_change()

      html = view |> form("#settings-form") |> render_submit()

      assert html =~ "Could not reach"
      assert has_element?(view, "#flash-error", "the provider could not be verified")
      assert has_element?(view, "#flash-info", "Forward-auth endpoint saved.")
      assert Settings.get("oidc_issuer") in [nil, ""]
      assert Settings.get("forward_auth_address") == "http://authelia:9091/api/verify"

      assert has_element?(view, "#settings-savebar", "2 unsaved changes")
      assert has_element?(view, "#settings-savebar", "Issuer URL, Client ID")
      refute has_element?(view, "#settings-savebar", "Forward auth address")
      assert field_value(view, "oidc", "issuer") == issuer
    end
  end

  describe "secrets" do
    test "a blank secret is not a change", %{conn: conn} do
      Settings.set("oidc_client_secret", "original", category: "auth", encrypt: true)
      view = open(conn, "authentication")

      edit(view, "oidc", "client_secret", "")
      refute has_element?(view, "#settings-savebar")

      view |> form("#settings-form") |> render_submit()
      assert Settings.get("oidc_client_secret") == "original"
      refute has_element?(view, "#flash-info")
    end

    test "a typed secret is a change, and is never echoed back", %{conn: conn} do
      view = open(conn, "dns")

      edit(view, "dns", "acme_dns_api_token", "tok-typed")

      assert has_element?(view, "#settings-savebar", "ACME DNS API token")
      refute render(view) =~ "tok-typed"
    end
  end

  describe "switching section" do
    test "clears pending changes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      edit(view, "general", "instance_name", "Edited Lab")
      assert has_element?(view, "#settings-savebar")

      view |> element("#settings-nav-dns") |> render_click()
      refute has_element?(view, "#settings-savebar")

      view |> element("#settings-nav-general") |> render_click()
      refute has_element?(view, "#settings-savebar")
      assert field_value(view, "general", "instance_name") == "Test Lab"
      assert Settings.get("instance_name") == "Test Lab"
    end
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

  defp field_value(view, ns, key) do
    view
    |> element("#settings-form")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[name='#{ns}[#{key}]']")
    |> Enum.map(fn node ->
      case LazyHTML.attribute(node, "value") do
        [value] -> value
        [] -> node |> LazyHTML.text() |> String.trim()
      end
    end)
    |> List.first()
    |> Kernel.||("")
  end

  defp selected_nav(view) do
    view
    |> element("#settings-nav")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[aria-current='page']")
    |> LazyHTML.attribute("id")
  end

  defp read_saved({:setting, key}), do: Settings.get(key)

  defp read_saved(:backup_root) do
    case TargetConfig.resolve() do
      {:ok, LocalDisk, %{root: root}} -> root
      _other -> nil
    end
  end

  defp backup_keys do
    keys = TargetConfig.settings_keys()
    [keys.kind, keys.compression, keys.root | Map.values(keys.s3)]
  end

  defp assert_frame_clean(view) do
    for id <- ~w(#settings-header #settings-nav #settings-savebar), has_element?(view, id) do
      html = view |> element(id) |> render()

      assert DaisyClasses.find(html) == [],
             "daisyUI in #{id}: #{inspect(DaisyClasses.find(html))}"
    end
  end
end
