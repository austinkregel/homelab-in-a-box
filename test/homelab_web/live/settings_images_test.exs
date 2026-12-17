defmodule HomelabWeb.SettingsImagesTest do
  # The Registry, Registries, Catalog and Users sections of Settings, built from the design
  # system's groups and rows: their key elements by id, each state they render, and the
  # controls that act at once (enable/disable the registry, catalog switches, role selects)
  # alongside the fields saved through `#settings-form`.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Accounts
  alias Homelab.Settings
  alias HomelabWeb.DaisyClasses
  alias HomelabWeb.SettingsLive.UsersSection

  setup :set_mox_global
  setup :verify_on_exit!

  @touched ~w(registry_enabled registry_username registry_password registry_host_ip
    registry_mirror_enabled ghcr_username ghcr_token ecr_access_key ecr_secret_key ecr_region
    docker_hub_token enabled_catalogs)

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

    on_exit(fn -> Enum.each(@touched, &Settings.delete/1) end)

    :ok
  end

  describe "registry" do
    test "while disabled: status, enable button, credentials and node setup, no Danger",
         %{conn: conn} do
      view = open(conn, "registry")
      domain = Homelab.Config.base_domain()

      assert has_element?(view, "#registry-requirements[role='note']", "*.#{domain}")
      assert has_element?(view, "#registry-dns-link[href='/settings?section=dns']")

      # Docker is unreachable in this test, and the pill is the container's state.
      assert has_element?(view, "#registry-state", "State unknown")
      refute has_element?(view, "#registry-state.hl-success")
      assert has_element?(view, "#registry-enable[phx-click='enable_registry']")
      refute has_element?(view, "#registry-danger")
      refute has_element?(view, "#registry-disable")

      for {id, name} <- [
            {"registry-username", "username"},
            {"registry-password", "password"},
            {"registry-host-ip", "host_ip"},
            {"registry-mirror-enabled", "mirror_enabled"}
          ] do
        assert has_element?(
                 view,
                 "#settings-form #registry-self-hosted ##{id}[name='registry[#{name}]']"
               )
      end

      assert has_element?(view, "#registry-mirror-enabled[type='checkbox'][role='switch']")
      refute has_element?(view, "#registry-mirror-enabled[checked]")

      assert has_element?(
               view,
               "#registry-push-commands .hl-mono",
               "docker push registry.#{domain}/myimage:latest"
             )

      assert has_element?(
               view,
               "#registry-mirror-config .hl-mono",
               "https://proxy-registry.#{domain}"
             )

      assert_clean(view)
    end

    test "while running: the Danger group disables it", %{conn: conn} do
      prev_client = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

      on_exit(fn ->
        if prev_client,
          do: Application.put_env(:homelab, :docker_client, prev_client),
          else: Application.delete_env(:homelab, :docker_client)
      end)

      # No container yet, and removing one succeeds: disabling reports the registry stopped
      # only when Docker confirms it.
      stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, {:not_found, %{}}} end)
      stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)

      Settings.set("registry_enabled", "true")
      view = open(conn, "registry")

      # The setting alone never makes the pill Running.
      refute has_element?(view, "#registry-state", "Running")
      refute has_element?(view, "#registry-enable")
      assert has_element?(view, "#registry-danger.hl-group-danger #registry-disable")
      assert_clean(view)

      view |> element("#registry-disable") |> render_click()

      assert Settings.get("registry_enabled") == "false"
      assert has_element?(view, "#flash-info", "Registry stopped")
      assert has_element?(view, "#registry-enable")
      refute has_element?(view, "#registry-danger")
    end

    test "Enable without credentials says what is missing and stays disabled", %{conn: conn} do
      view = open(conn, "registry")

      view |> element("#registry-enable") |> render_click()

      assert has_element?(view, "#flash-error", "Set a username and password")
      assert Settings.get("registry_enabled") == "false"
      assert has_element?(view, "#registry-enable")
    end

    test "the mirror switch is an unsaved change until saved", %{conn: conn} do
      view = open(conn, "registry")

      view
      |> form("#settings-form", registry: %{"mirror_enabled" => "true"})
      |> render_change()

      assert has_element?(view, "#settings-savebar", "Run the docker.io pull-through mirror")
      assert has_element?(view, "#registry-mirror-enabled[checked]")
      assert has_element?(view, "#registry-self-hosted .hl-switch[aria-checked='true']")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("registry_mirror_enabled") == "true"
      refute has_element?(view, "#settings-savebar")
      assert has_element?(view, "#registry-mirror-enabled[checked]")
    end

    test "switching the mirror off is saved as false", %{conn: conn} do
      Settings.set("registry_mirror_enabled", "true")
      view = open(conn, "registry")
      assert has_element?(view, "#registry-mirror-enabled[checked]")

      render_change(view, "settings_change", %{"registry" => %{"mirror_enabled" => "false"}})

      assert has_element?(view, "#settings-savebar", "Run the docker.io pull-through mirror")
      assert has_element?(view, "#registry-self-hosted .hl-switch[aria-checked='false']")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("registry_mirror_enabled") == "false"
    end
  end

  describe "registries" do
    test "one group per registry in the settings form, each saying what is stored",
         %{conn: conn} do
      view = open(conn, "registries")

      for id <- ~w(registry-ghcr registry-ecr registry-dockerhub) do
        assert has_element?(
                 view,
                 "#settings-form ##{id}.hl-group .hl-group-head p",
                 "Not configured"
               )
      end

      assert has_element?(view, "#registry-ghcr #registry-ghcr-username")
      assert has_element?(view, "#registry-ghcr #registry-ghcr-token[type='password']")
      assert has_element?(view, "#registry-ecr #registry-ecr-access-key")
      assert has_element?(view, "#registry-ecr #registry-ecr-secret-key[type='password']")
      assert has_element?(view, "#registry-ecr #registry-ecr-region")
      assert has_element?(view, "#registry-dockerhub #registry-dockerhub-token[type='password']")
      assert_clean(view)
    end

    test "has no Test buttons, since nothing tests a registry credential", %{conn: conn} do
      view = open(conn, "registries")

      refute has_element?(view, "#settings-form button")
    end

    test "the GitHub username placeholder is a neutral example", %{conn: conn} do
      view = open(conn, "registries")

      assert has_element?(view, "#registry-ghcr-username[placeholder='your-github-user']")
    end

    test "stored credentials show as saved, never echoed", %{conn: conn} do
      Settings.set("ghcr_token", "ghp_stored", encrypt: true)
      Settings.set("ecr_access_key", "AKIA_STORED", encrypt: true)
      Settings.set("docker_hub_token", "dckr_stored", encrypt: true)
      view = open(conn, "registries")

      assert has_element?(view, "#registry-ghcr .hl-group-head p", "Token saved")
      assert has_element?(view, "#registry-ecr .hl-group-head p", "Access key saved")
      assert has_element?(view, "#registry-dockerhub .hl-group-head p", "Token saved")
      assert has_element?(view, "#registry-ghcr-token[placeholder='••••••••']")
      refute has_element?(view, "#registry-ghcr-token[value]")
      refute has_element?(view, "#registry-ecr-access-key[value]")
      assert_clean(view)
    end

    test "saving an ECR key updates its group", %{conn: conn} do
      view = open(conn, "registries")

      view
      |> form("#settings-form", registry: %{"ecr_access_key" => "AKIA123"})
      |> render_submit()

      assert Settings.get("ecr_access_key") == "AKIA123"
      assert has_element?(view, "#registry-ecr .hl-group-head p", "Access key saved")
    end
  end

  describe "catalog" do
    test "each source is a switch in one group, with the enabled count", %{conn: conn} do
      view = open(conn, "catalog")
      all = Homelab.Config.all_application_catalogs()

      refute has_element?(view, "#settings-form")

      for mod <- all do
        id = mod.driver_id()
        assert has_element?(view, "#catalog-sources #catalog-source-#{id}", mod.display_name())

        assert has_element?(
                 view,
                 "#catalog-toggle-#{id}[role='switch'][phx-click='toggle_catalog'][phx-value-id='#{id}']"
               )
      end

      assert has_element?(view, "#catalog-toggle-os_bases[aria-checked='true']")
      assert has_element?(view, "#catalog-toggle-curated[aria-checked='false']")

      assert has_element?(
               view,
               "#catalog-sources .hl-group-head p",
               "1 of #{length(all)} enabled"
             )

      assert_clean(view)
    end

    test "a switch saves at once and flips back", %{conn: conn} do
      view = open(conn, "catalog")
      total = length(Homelab.Config.all_application_catalogs())

      view |> element("#catalog-toggle-curated") |> render_click()

      assert "curated" in Jason.decode!(Settings.get("enabled_catalogs"))
      assert has_element?(view, "#catalog-toggle-curated[aria-checked='true']")
      assert has_element?(view, "#catalog-sources .hl-group-head p", "2 of #{total} enabled")
      refute has_element?(view, "#settings-savebar")

      view |> element("#catalog-toggle-curated") |> render_click()

      refute "curated" in Jason.decode!(Settings.get("enabled_catalogs"))
      assert has_element?(view, "#catalog-toggle-curated[aria-checked='false']")
    end
  end

  describe "users" do
    test "a table of every account with a role select per person", %{conn: conn, user: user} do
      service = insert(:user, sub: "service:mcp", email: "mcp@service.local", role: :service)
      view = open(conn, "users")

      refute has_element?(view, "#settings-form")
      assert has_element?(view, "#users .hl-group-head p", "1 user · 1 service")
      assert has_element?(view, "#users .hl-table-well #user-#{user.id}", user.email)

      assert has_element?(
               view,
               "#user-role-form-#{user.id}[phx-change='update_user_role'] #user-role-#{user.id}:not([disabled]) option[value='admin'][selected]"
             )

      assert has_element?(view, "#user-#{service.id} .hl-tag", "Service")

      assert has_element?(
               view,
               "#user-role-#{service.id}[disabled][title] option[value='service'][selected]"
             )

      refute has_element?(view, "#users-empty")
      assert_clean(view)
    end

    test "changing a role saves it at once", %{conn: conn} do
      other = insert(:user, role: :admin)
      view = open(conn, "users")

      view |> form("#user-role-form-#{other.id}", %{"role" => "member"}) |> render_change()

      assert Accounts.get_user(other.id).role == :member
      assert has_element?(view, "#flash-info", "User role updated")
      assert has_element?(view, "#user-role-#{other.id} option[value='member'][selected]")
    end

    test "with no accounts it shows the empty state instead of a table" do
      html = render_component(&UsersSection.section/1, users: [])
      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.query(doc, "#users #users-empty") |> Enum.count() == 1
      assert LazyHTML.query(doc, "#users .hl-table-well") |> Enum.count() == 0
      assert LazyHTML.query(doc, "#users .hl-group-head p") |> Enum.count() == 0
      assert DaisyClasses.find(html) == []
    end
  end

  defp open(conn, section) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=#{section}")
    view
  end

  defp assert_clean(view) do
    html = view |> element("[id^='settings-section-']") |> render()
    assert DaisyClasses.find(html) == [], "daisyUI: #{inspect(DaisyClasses.find(html))}"
  end
end
