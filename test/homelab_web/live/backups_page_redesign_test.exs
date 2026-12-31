defmodule HomelabWeb.BackupsPageRedesignTest do
  @moduledoc """
  What the Backups page shows for each state its data can be in: nothing deployed, every
  deployment's coverage, the repository while it loads, fails, is empty and holds
  snapshots, and the history of runs including why one failed.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups
  alias Homelab.Backups.Failure
  alias Homelab.BackupTarget
  alias Homelab.Deployments
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    paths = BackupTarget.configure_local()
    BackupTarget.confirm_recovery_key()
    {:ok, paths: paths}
  end

  # Renders the page once the repository listing has been read.
  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/backups")
    html = render_async(view)
    assert DaisyClasses.find(html) == []
    {view, html}
  end

  defp deploy(name) do
    tenant = insert(:tenant)
    template = insert(:app_template, name: name)
    insert(:deployment, tenant: tenant, app_template: template, status: :running)
  end

  describe "with nothing deployed" do
    test "shows the header, and empty coverage, repository and history", %{conn: conn} do
      {view, _html} = open(conn)

      assert has_element?(view, "#backups-header h1", "Backups")
      refute has_element?(view, "#backups-header .hl-header-facts")

      assert has_element?(
               view,
               "#backups-header #backup-now-button.hl-btn-primary[phx-click=toggle_backup_dropdown]",
               "Back up now"
             )

      assert has_element?(view, "#coverage-empty", "Nothing is deployed yet")
      refute has_element?(view, "#coverage-table")
      refute has_element?(view, "#coverage-count")

      assert has_element?(view, "#repository-empty", "The repository holds no snapshots")
      assert has_element?(view, "#repository-count", "0 snapshots")

      assert has_element?(view, "#backups-empty", "No backups yet")
      refute has_element?(view, "#backup-runs")
      refute has_element?(view, "#history-count")
    end

    test "the Back up now menu says there is nothing to back up", %{conn: conn} do
      {view, _html} = open(conn)

      html = view |> element("#backup-now-button") |> render_click()
      assert DaisyClasses.find(html) == []

      assert has_element?(view, "#backup-dropdown[role=menu]")
      assert has_element?(view, "#backup-dropdown-empty", "Nothing is deployed yet")
      refute has_element?(view, "#backup-dropdown [phx-click=trigger_backup]")
    end
  end

  describe "coverage" do
    test "lists every deployment with its real state, not only those with backups", %{
      conn: conn
    } do
      protected = deploy("Plex")
      unverified = deploy("Synapse")
      unprotected = deploy("Radarr")

      insert(:backup_job,
        deployment: protected,
        status: :completed,
        manifest: backup_manifest(protected),
        snapshot_id: "s1",
        completed_at: ~U[2026-12-16 04:15:00Z]
      )

      insert(:backup_job, deployment: unverified, status: :failed, error_message: "disk full")

      {view, _html} = open(conn)

      assert has_element?(view, "#coverage-count", "1 of 3 protected")

      row = "#coverage-table #coverage-#{protected.id}"

      assert has_element?(
               view,
               "#{row} a[href='/deployments/#{protected.id}?tab=backups']",
               "Plex"
             )

      assert has_element?(view, "#{row} td", protected.tenant.name)
      assert has_element?(view, "#{row} span.hl-mono", "2026-12-16 04:15")
      assert has_element?(view, "#{row} .hl-pill.hl-success", "Protected")

      row = "#coverage-table #coverage-#{unverified.id}"
      assert has_element?(view, "#{row} td", "No successful run")
      refute has_element?(view, "#{row} span.hl-mono")
      assert has_element?(view, "#{row} .hl-pill.hl-error", "Never succeeded")

      row = "#coverage-table #coverage-#{unprotected.id}"
      assert has_element?(view, "#{row} a", "Radarr")
      assert has_element?(view, "#{row} td", "Never run")
      assert has_element?(view, "#{row} .hl-pill.hl-error", "Unprotected")

      refute has_element?(view, "#coverage-empty")
    end

    test "an app with a question, one partly backed up and one that keeps nothing", %{
      conn: conn
    } do
      asked = deploy("Jellyfin")
      stateless = insert(:app_template, name: "Whoami", volumes: [])
      nothing = insert(:deployment, app_template: stateless)

      two =
        insert(:app_template,
          name: "Gitea",
          volumes: [%{"container_path" => "/data"}, %{"container_path" => "/config"}]
        )

      partial = insert(:deployment, app_template: two)

      insert(:backup_job,
        deployment: partial,
        status: :completed,
        manifest: backup_manifest(partial, ["/data"])
      )

      Homelab.Repo.insert!(%Homelab.Backups.Mount{
        deployment_id: asked.id,
        container_path: "/data",
        source: asked |> backup_manifest() |> get_in(["mounts", Access.at(0), "source"]),
        storage: :unknown,
        filesystem: "fuse.mergerfs",
        question: :unknown_filesystem,
        found: "fuse.mergerfs"
      })

      {view, _html} = open(conn)

      assert has_element?(view, "#coverage-#{asked.id} .hl-pill.hl-warning", "Action needed")

      assert has_element?(
               view,
               "#coverage-#{asked.id}-volumes[href='/deployments/#{asked.id}?tab=volumes']"
             )

      assert has_element?(view, "#coverage-#{partial.id} .hl-pill.hl-warning", "Partly protected")
      assert has_element?(view, "#coverage-#{partial.id}-volumes")
      assert has_element?(view, "#coverage-#{nothing.id} .hl-pill", "Nothing to back up")
      refute has_element?(view, "#coverage-#{nothing.id}-volumes")

      # An app with nothing to back up is not one left unprotected.
      assert has_element?(view, "#coverage-count", "0 of 2 protected")
    end
  end

  describe "repository" do
    test "says it is reading the repository before the listing arrives", %{conn: conn} do
      html = conn |> get(~p"/backups") |> html_response(200)
      document = LazyHTML.from_document(html)

      assert DaisyClasses.find(html) == []
      assert LazyHTML.query(document, "#repository-loading .hl-spin") |> Enum.count() == 1
      assert LazyHTML.query(document, "#repository-table") |> Enum.count() == 0
      assert LazyHTML.query(document, "#repository-count") |> Enum.count() == 0
    end

    test "an unreadable repository is an error notice with the reason", %{conn: conn} do
      BackupTarget.unconfigure()

      {view, _html} = open(conn)

      assert has_element?(
               view,
               "#repository-error.hl-notice.hl-error[role=alert]",
               "Could not read the repository"
             )

      assert has_element?(view, "#repository-error code", "no_target_configured")
      refute has_element?(view, "#repository-table")
      refute has_element?(view, "#repository-empty")
      refute has_element?(view, "#repository-count")
    end

    test "each snapshot shows its key and size, and whether its deployment still exists", %{
      conn: conn
    } do
      kept = deploy("Plex")
      dropped = deploy("Lidarr")

      BackupTarget.seed_service!(kept.app_template.slug, %{"a.txt" => "kept"})
      BackupTarget.seed_service!(dropped.app_template.slug, %{"b.txt" => "dropped"})

      {:ok, kept_job} = Backups.execute_backup(insert(:backup_job, deployment: kept))
      {:ok, dropped_job} = Backups.execute_backup(insert(:backup_job, deployment: dropped))
      {:ok, _} = Deployments.delete_deployment(dropped)

      {view, html} = open(conn)

      assert has_element?(view, "#repository-count", "2 snapshots · 1 with no deployment")

      rows =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#repository-table tr")
        |> Enum.map(fn row ->
          {row |> LazyHTML.query("td.hl-mono") |> LazyHTML.text(),
           row |> LazyHTML.query(".hl-pill") |> LazyHTML.attribute("class") |> List.first(),
           row |> LazyHTML.query(".hl-pill") |> LazyHTML.text() |> String.trim(),
           row |> LazyHTML.query("td.hl-num") |> LazyHTML.text() |> String.trim()}
        end)
        |> Map.new(fn {key, class, word, size} ->
          {String.trim(key), {String.trim(class), word, size}}
        end)

      kept_key = kept_job.archive_key
      dropped_key = dropped_job.archive_key
      assert map_size(rows) == 2

      assert %{
               ^kept_key => {"hl-pill", "Tracked", kept_size},
               ^dropped_key => {"hl-pill hl-warning", "No deployment", dropped_size}
             } = rows

      assert kept_size =~ ~r/^\d+(\.\d+)? (B|KB|MB)$/
      assert dropped_size =~ ~r/^\d+(\.\d+)? (B|KB|MB)$/
      refute has_element?(view, "#repository-loading")
      refute has_element?(view, "#repository-empty")
    end
  end

  describe "history" do
    setup do
      {:ok, deployment: deploy("Plex")}
    end

    test "a completed run with an archive can be restored or deleted", %{
      conn: conn,
      deployment: dep
    } do
      job =
        insert(:backup_job,
          deployment: dep,
          status: :completed,
          snapshot_id: "snap",
          size_bytes: 5_000_000,
          scheduled_at: ~U[2026-12-16 04:08:00Z],
          completed_at: ~U[2026-12-16 04:09:00Z]
        )

      {view, _html} = open(conn)
      row = "#backup-runs #backup-#{job.id}"

      assert has_element?(view, "#history-count", "1 run")
      assert has_element?(view, "#{row} td", "Plex")
      assert has_element?(view, "#{row} td", dep.tenant.name)
      assert has_element?(view, "#{row} .hl-pill.hl-success", "Completed")
      assert has_element?(view, "#{row} td.hl-num", "4.8 MB")
      assert has_element?(view, "#{row} td", "Dec 16, 2026 04:08")

      assert has_element?(
               view,
               "#{row} #restore-#{job.id}.hl-btn-secondary[phx-click=confirm_restore][phx-value-backup_id='#{job.id}']",
               "Restore"
             )

      assert has_element?(
               view,
               "#{row} #delete-backup-#{job.id}.hl-btn-danger[phx-click=delete_backup][data-confirm]",
               "Delete"
             )

      refute has_element?(view, "#backup-error-#{job.id}")
      refute has_element?(view, "#backups-empty")
    end

    test "a failed run shows its stored reason on its row and can only be deleted", %{
      conn: conn,
      deployment: dep
    } do
      job =
        insert(:backup_job,
          deployment: dep,
          status: :failed,
          error_message: Failure.to_message(:no_target_configured)
        )

      %{summary: summary, fix: fix} = Failure.describe(:no_target_configured)

      {view, _html} = open(conn)
      failure = "#backup-#{job.id} #backup-error-#{job.id}"

      assert has_element?(view, "#backup-#{job.id} .hl-pill.hl-error", "Failed")
      assert has_element?(view, "#{failure} p.hl-ink-error", summary)
      assert has_element?(view, "#{failure} p.hl-subtle", fix)
      assert has_element?(view, "#{failure} details code", "no_target_configured")
      assert has_element?(view, "#backup-#{job.id} td.hl-num .hl-ink-faint", "—")
      refute has_element?(view, "#restore-#{job.id}")
      assert has_element?(view, "#delete-backup-#{job.id}")
    end

    test "a running run can be neither restored nor deleted; a pending one is a warning", %{
      conn: conn,
      deployment: dep
    } do
      running = insert(:backup_job, deployment: dep, status: :running)
      pending = insert(:backup_job, deployment: dep, status: :pending)

      {view, _html} = open(conn)

      assert has_element?(view, "#history-count", "2 runs")
      assert has_element?(view, "#backup-#{running.id} .hl-pill.hl-info", "In progress")
      refute has_element?(view, "#restore-#{running.id}")
      refute has_element?(view, "#delete-backup-#{running.id}")

      assert has_element?(view, "#backup-#{pending.id} .hl-pill.hl-warning", "Pending")
      assert has_element?(view, "#delete-backup-#{pending.id}")
    end

    test "the Back up now menu lists each deployment and closes after a run", %{
      conn: conn,
      deployment: dep
    } do
      {view, _html} = open(conn)

      refute has_element?(view, "#backup-dropdown")
      assert has_element?(view, "#backup-now-button[aria-expanded=false]")

      view |> element("#backup-now-button") |> render_click()

      assert has_element?(view, "#backup-now-button[aria-expanded=true]")

      assert has_element?(
               view,
               "#backup-dropdown #backup-now-#{dep.id}[role=menuitem][phx-click=trigger_backup][phx-value-deployment_id='#{dep.id}']",
               "Plex (#{dep.tenant.name})"
             )

      html = view |> element("#backup-now-#{dep.id}") |> render_click()
      assert DaisyClasses.find(html) == []

      refute has_element?(view, "#backup-dropdown")
      [job] = Backups.list_backup_jobs_for_deployment(dep.id)
      assert has_element?(view, "#backup-runs #backup-#{job.id}")
    end
  end
end
