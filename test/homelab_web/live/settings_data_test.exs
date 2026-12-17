defmodule HomelabWeb.SettingsDataTest do
  # The Data sections of Settings, Backups and Import, rendered through the LiveView in each
  # state their assigns produce. Every render is checked for daisyUI classes.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups.Keys
  alias Homelab.Backups.TargetConfig
  alias Homelab.Deployments.Releases
  alias Homelab.Settings
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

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

    prev_client = Application.get_env(:homelab, :docker_client)
    prev_secrets = System.get_env("HOMELAB_SECRETS_DIR")
    prev_containerized = Application.get_env(:homelab, :containerized)

    dir = Path.join(System.tmp_dir!(), "hiab-settings-data-#{System.unique_integer([:positive])}")
    System.put_env("HOMELAB_SECRETS_DIR", dir)

    on_exit(fn ->
      if prev_client,
        do: Application.put_env(:homelab, :docker_client, prev_client),
        else: Application.delete_env(:homelab, :docker_client)

      if prev_secrets,
        do: System.put_env("HOMELAB_SECRETS_DIR", prev_secrets),
        else: System.delete_env("HOMELAB_SECRETS_DIR")

      if is_nil(prev_containerized),
        do: Application.delete_env(:homelab, :containerized),
        else: Application.put_env(:homelab, :containerized, prev_containerized)

      File.rm_rf(dir)
      Settings.delete("backup_recovery_key_escrowed")
      Enum.each(backup_keys(), &Settings.evict/1)
      Enum.each(~w(adoption_root managed_root), &Settings.evict/1)
      Application.delete_env(:homelab, :adoption_root)
      Application.delete_env(:homelab, :managed_root)
    end)

    :ok
  end

  defp open(conn, section) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=#{section}")
    view
  end

  defp assert_clean(view) do
    html = view |> element("[id^='settings-section-']") |> render()
    assert DaisyClasses.find(html) == [], "daisyUI: #{inspect(DaisyClasses.find(html))}"
  end

  defp backup_keys do
    keys = TargetConfig.settings_keys()
    [keys.kind, keys.compression, keys.root | Map.values(keys.s3)]
  end

  describe "backups: destination" do
    test "an unconfigured local disk shows its rows in the Destination group", %{conn: conn} do
      view = open(conn, "backups")

      assert has_element?(view, "#settings-form #backups-destination")
      assert has_element?(view, "#backup-kind-local_disk[aria-pressed='true']")
      assert has_element?(view, "#backup-kind-s3[aria-pressed='false']")
      assert has_element?(view, "#backup-target-status.hl-ink-warning", "Not configured")
      assert has_element?(view, "#backup-root-row input[name='target[root]']")
      assert has_element?(view, "#backup-compression-row select[name='target[compression]']")
      refute has_element?(view, "#backup-s3-bucket-row")
      assert_clean(view)
    end

    test "choosing S3 is an unsaved change that swaps in the S3 rows", %{conn: conn} do
      view = open(conn, "backups")

      view |> element("#backup-kind-s3") |> render_click()

      assert has_element?(view, "#backup-kind-s3[aria-pressed='true']")
      assert has_element?(view, "#settings-form input[name='target[kind]'][value='s3']")
      assert has_element?(view, "#settings-savebar", "Destination")

      for row <- ~w(endpoint bucket region prefix access-key secret-key storage-class) do
        assert has_element?(view, "#backup-s3-#{row}-row")
      end

      assert has_element?(view, "#backup-s3-secret-key-row input[type='password'][value='']")
      refute has_element?(view, "#backup-root-row")
      assert_clean(view)

      view |> element("#settings-discard") |> render_click()

      assert has_element?(view, "#backup-kind-local_disk[aria-pressed='true']")
      refute has_element?(view, "#settings-savebar")
    end

    test "saving a usable root reports where backups are written", %{conn: conn} do
      view = open(conn, "backups")

      view
      |> form("#settings-form", %{"target" => %{"root" => "/media/backups"}})
      |> render_submit()

      assert has_element?(view, "#backup-target-status.hl-ink-success", "Local disk")
      assert has_element?(view, "#backup-root-row input[value='/media/backups']")
      assert_clean(view)
    end
  end

  describe "backups: recovery key" do
    test "without a key, offers to generate one and nothing else", %{conn: conn} do
      view = open(conn, "backups")

      assert has_element?(view, "#recovery-key-row #generate-recovery-key")
      refute has_element?(view, "#recovery-key-escrow")
      refute has_element?(view, "#recovery-key-fingerprint-row")
      refute has_element?(view, "#recovery-key-reveal-row")
      assert_clean(view)
    end

    test "generating reveals the key at once, unstored, without a save bar", %{conn: conn} do
      view = open(conn, "backups")

      view |> element("#generate-recovery-key") |> render_click()

      {:ok, key} = Keys.read()
      assert has_element?(view, "#recovery-key-value", Keys.format(key))
      assert has_element?(view, "#recovery-key-escrow.hl-warning", "Not yet stored")
      assert has_element?(view, "#recovery-key-fingerprint", Keys.fingerprint_of(key))
      assert has_element?(view, "#recovery-key-revealed-row #confirm-recovery-key-escrow")
      refute has_element?(view, "#recovery-key-reveal-row")
      refute has_element?(view, "#settings-savebar")
      assert_clean(view)
    end

    test "a stored key is hidden until revealed; confirming marks it stored", %{conn: conn} do
      key = Keys.ensure!()
      view = open(conn, "backups")

      assert has_element?(view, "#recovery-key-fingerprint", Keys.fingerprint_of(key))
      refute has_element?(view, "#recovery-key-value")
      assert_clean(view)

      view |> element("#reveal-recovery-key") |> render_click()
      assert has_element?(view, "#recovery-key-value", Keys.format(key))
      assert_clean(view)

      view |> element("#confirm-recovery-key-escrow") |> render_click()

      assert Keys.escrowed?()
      assert has_element?(view, "#recovery-key-escrow.hl-success", "Stored off this machine")
      refute has_element?(view, "#recovery-key-value")

      view |> element("#reveal-recovery-key") |> render_click()
      refute has_element?(view, "#confirm-recovery-key-escrow")

      view |> element("#hide-recovery-key") |> render_click()
      refute has_element?(view, "#recovery-key-value")
      assert has_element?(view, "#reveal-recovery-key")
      refute has_element?(view, "#settings-savebar")
      assert_clean(view)
    end
  end

  describe "import: before discovery" do
    test "shows the scan row and both roots read-only", %{conn: conn} do
      Application.put_env(:homelab, :adoption_root, "/srv/appdata")
      Application.put_env(:homelab, :managed_root, "/mnt/tank/managed")
      Settings.evict("adoption_root")
      Settings.evict("managed_root")

      view = open(conn, "import")

      assert has_element?(
               view,
               "#import-stack #import-discover[phx-click='run_discovery']",
               "Discover"
             )

      assert has_element?(view, "#import-scan-row", "Not scanned yet")
      assert has_element?(view, "#import-roots #import-adoption-root", "/srv/appdata")
      assert has_element?(view, "#import-roots #import-managed-root", "/mnt/tank/managed")
      assert has_element?(view, "#import-roots-edit[href='/settings?section=infrastructure']")
      refute has_element?(view, "#import-managed-root-notice")

      for id <- ~w(import-discovered import-data-location import-migration-plan import-result
                   import-stranded import-incomplete import-error) do
        refute has_element?(view, "##{id}")
      end

      assert_clean(view)
    end

    test "an unset managed root on a containerized install is called out", %{conn: conn} do
      Application.put_env(:homelab, :containerized, true)
      Settings.evict("managed_root")

      view = open(conn, "import")

      assert has_element?(view, "#import-managed-root-unset.hl-ink-error", "Not set")
      assert has_element?(view, "#import-managed-root-notice[role='alert']")
      refute has_element?(view, "#import-managed-root")
      assert_clean(view)
    end
  end

  describe "import: discovery" do
    setup do
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      Application.put_env(:homelab, :adoption_root, "/srv/appdata")
      Settings.evict("adoption_root")
      :ok
    end

    defp serve_containers(mount_source) do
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
                 "Source" => mount_source,
                 "Destination" => "/var/lib/postgresql/data",
                 "RW" => true
               }
             ]
           }}
      end)
    end

    test "a daemon that cannot be read is an error notice, not an empty list", %{conn: conn} do
      stub(Homelab.Mocks.DockerClient, :get, fn _, _ -> {:error, :econnrefused} end)
      view = open(conn, "import")

      view |> element("#import-discover") |> render_click()

      assert has_element?(view, "#import-error[role='alert']", "Discovery failed")
      refute has_element?(view, "#import-discovered")
      refute has_element?(view, "#import-migration-plan")
      assert_clean(view)
    end

    test "nothing under the root says so and how many containers were scanned",
         %{conn: conn} do
      serve_containers("/opt/elsewhere/pg")
      view = open(conn, "import")

      view |> element("#import-discover") |> render_click()

      assert has_element?(view, "#import-discover", "Re-scan")
      assert has_element?(view, "#import-discovered", "0 found")
      assert has_element?(view, "#import-nothing-found", "/srv/appdata")
      refute has_element?(view, "#import-data-location")
      refute has_element?(view, "#import-migration-plan")
      assert_clean(view)
    end

    test "a found service is a row with a switch, counted and selected", %{conn: conn} do
      serve_containers("/srv/appdata/pg")
      view = open(conn, "import")

      view |> element("#import-discover") |> render_click()

      assert has_element?(view, "#import-discovered", "1 found · 1 selected")
      assert has_element?(view, "#import-service-row-homelab-postgres", "postgres:16.2 · uid 999")
      assert has_element?(view, "#import-service-row-homelab-postgres", "1 preserve")

      assert has_element?(
               view,
               "#import-service-row-homelab-postgres",
               "/var/lib/postgresql/data ← /srv/appdata/pg"
             )

      assert has_element?(view, "#import-service-homelab-postgres[aria-checked='true']")
      assert has_element?(view, "#import-strategy-migrate[aria-pressed='true']")
      refute has_element?(view, "#import-preview[disabled]")
      refute has_element?(view, "#import-plan-steps")
      assert_clean(view)

      view |> element("#import-service-homelab-postgres") |> render_click()

      assert has_element?(view, "#import-service-homelab-postgres[aria-checked='false']")
      assert has_element?(view, "#import-discovered", "1 found · 0 selected")
      assert has_element?(view, "#import-preview[disabled]")
    end

    test "the preview lists every step; changing the data location drops it", %{conn: conn} do
      serve_containers("/srv/appdata/pg")
      view = open(conn, "import")
      view |> element("#import-discover") |> render_click()

      view |> element("#import-preview") |> render_click()

      assert has_element?(view, "#import-migration-plan", "1 service · not run")
      assert has_element?(view, "#import-plan-steps tr td", "1 · Copy, stack stays up")
      assert has_element?(view, "#import-plan-steps tr td", "2 · Cutover, one outage")
      assert has_element?(view, "#import-plan-steps tr td.hl-mono", "migrate_volume")
      assert has_element?(view, "#import-plan-steps tr td", "homelab-postgres")
      assert has_element?(view, "#import-plan-steps tr td span.hl-mono", "abc123")
      assert has_element?(view, "#import-tenant-form #import-tenant-select")
      assert has_element?(view, "#import-apply[phx-click='apply_import']")
      assert_clean(view)

      view |> element("#import-strategy-in_place") |> render_click()

      assert has_element?(view, "#import-strategy-in_place[aria-pressed='true']")
      refute has_element?(view, "#import-plan-steps")
      refute has_element?(view, "#import-apply")

      view |> element("#import-preview") |> render_click()
      refute has_element?(view, "#import-plan-steps tr td.hl-mono", "migrate_volume")
      assert_clean(view)
    end

    test "applying shows each started import with a link to it", %{conn: conn} do
      tenant = insert(:tenant)
      serve_containers("/srv/appdata/pg")
      view = open(conn, "import")
      view |> element("#import-discover") |> render_click()
      view |> element("#import-preview") |> render_click()

      view
      |> element("#import-tenant-form")
      |> render_change(%{"tenant_id" => to_string(tenant.id)})

      view |> element("#import-apply") |> render_click()

      deployment = Homelab.Repo.get_by!(Homelab.Deployments.Deployment, tenant_id: tenant.id)

      assert has_element?(
               view,
               "#import-result #import-result-open-#{deployment.id}[href='/deployments/#{deployment.id}']"
             )

      refute has_element?(view, "#import-plan-steps")
      assert_clean(view)
    end

    test "an earlier import is shown with retry framing and a stuck release can be abandoned",
         %{conn: conn} do
      serve_containers("/srv/appdata/pg")
      space = insert(:tenant, name: "Home Lab")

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

      {:ok, release} = Releases.plan_release(deployment, [%{type: :app_container}])
      {:ok, release} = Releases.transition_release(release, :rolling_back, [:planning])

      view = open(conn, "import")

      assert has_element?(
               view,
               "#import-incomplete #import-incomplete-#{deployment.id}",
               "Home Lab"
             )

      assert has_element?(
               view,
               "#import-incomplete-open-#{deployment.id}[href='/deployments/#{deployment.id}']"
             )

      view |> element("#import-discover") |> render_click()

      assert has_element?(
               view,
               "#import-existing-homelab-postgres",
               "Already imported into Home Lab"
             )

      assert has_element?(view, "#import-existing-homelab-postgres", "retry")
      assert has_element?(view, "#import-service-homelab-postgres[aria-checked='false']")
      assert has_element?(view, "#import-discovered", "1 found · 0 selected")

      abandon = "#import-abandon-#{release.id}"
      assert has_element?(view, "#{abandon}[phx-value-id='#{release.id}']")

      confirm =
        view
        |> element(abandon)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-confirm")

      assert [text] = confirm
      assert text =~ "no container is stopped, started or removed"
      assert_clean(view)

      view |> element(abandon) |> render_click()

      assert Releases.get_active_release(deployment.id) == nil
      refute has_element?(view, abandon)
    end

    test "a deployment stranded on a Swarm service offers Reclaim", %{conn: conn} do
      tenant = insert(:tenant)
      template = insert(:app_template, name: "Plex")

      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          external_id: "svc0123456789abcdef"
        )

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts ->
          {:ok, [%{"ID" => "svc0123456789abcdef", "Spec" => %{"Name" => "homelab_plex"}}]}

        "/containers/json?all=true&filters=" <> _, _opts ->
          {:ok, [%{"Id" => "task1"}]}
      end)

      view = open(conn, "import")

      row = "#import-stranded #import-stranded-#{deployment.id}"
      assert has_element?(view, row, "Plex")
      assert has_element?(view, row, "homelab_plex")
      assert has_element?(view, row, "svc012345678")
      assert has_element?(view, row, "1 task container(s)")

      assert has_element?(
               view,
               "#import-reclaim-#{deployment.id}[phx-click='reclaim_deployment'][phx-value-id='#{deployment.id}'][data-confirm]"
             )

      assert_clean(view)
    end

    test "Reclaim plans the re-deploy and takes the operator to its release", %{conn: conn} do
      deployment =
        insert(:deployment,
          tenant: insert(:tenant),
          app_template: insert(:app_template, name: "Plex"),
          external_id: "svc0123456789abcdef"
        )

      {:ok, tasks} = Agent.start_link(fn -> [%{"Id" => "task1"}] end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts ->
          {:ok, [%{"ID" => "svc0123456789abcdef", "Spec" => %{"Name" => "homelab_plex"}}]}

        "/containers/json?all=true&filters=" <> _, _opts ->
          {:ok, Agent.get(tasks, & &1)}
      end)

      stub(Homelab.Mocks.DockerClient, :delete, fn "/services/svc0123456789abcdef", _opts ->
        Agent.update(tasks, fn _ -> [] end)
        {:ok, %{}}
      end)

      view = open(conn, "import")
      view |> element("#import-reclaim-#{deployment.id}") |> render_click()

      release = Releases.driving_release(deployment.id)
      assert release.plan["kind"] == "start"

      path = "/deployments/#{deployment.id}?tab=releases"
      assert {^path, %{"info" => info}} = assert_redirect(view)
      assert info =~ "release ##{release.id} is planned"
    end
  end
end
