defmodule HomelabWeb.DeploymentPageFixesTest do
  @moduledoc """
  The deployment page keeping up with the data behind it: a backup run's progress and
  result reach an open Backups tab, a Volumes save keeps every field of a mount it never
  showed, and changing only the backend protocol counts as a change.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups
  alias Homelab.Deployments

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:error, :not_found} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:deploy, fn _spec -> {:ok, "recreated_container"} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    :ok
  end

  defp open(conn, deployment, tab) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=#{tab}")
    view
  end

  describe "the Backups tab follows a run without a reload" do
    setup do
      deployment =
        insert(:deployment,
          tenant: insert(:tenant),
          app_template: insert(:app_template),
          status: :running,
          external_id: "container_backups"
        )

      %{deployment: deployment}
    end

    test "Back up now shows the queued run at once", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "backups")

      view |> element("#backup-now") |> render_click()

      [job] = Backups.list_backup_jobs_for_deployment(dep.id)
      assert has_element?(view, "#backup-job-#{job.id} .hl-pill", "Pending")
      refute has_element?(view, "#backups-empty")
    end

    test "a run that starts, then completes, is shown in each state", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "backups")

      {:ok, job} =
        Backups.create_backup_job(%{
          deployment_id: dep.id,
          scheduled_at: DateTime.utc_now(),
          manifest: backup_manifest(dep)
        })

      assert has_element?(view, "#backup-job-#{job.id} .hl-pill", "Pending")

      {:ok, job} = Backups.start_backup(job)
      assert has_element?(view, "#backup-job-#{job.id} .hl-pill", "In progress")

      {:ok, job} = Backups.complete_backup(job, "snap-1", 2048)
      assert has_element?(view, "#backup-job-#{job.id} .hl-pill", "Completed")
      assert has_element?(view, "#backups-last")
    end

    test "a run that fails shows its reason", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "backups")

      {:ok, job} =
        Backups.create_backup_job(%{deployment_id: dep.id, scheduled_at: DateTime.utc_now()})

      {:ok, job} = Backups.start_backup(job)
      {:ok, job} = Backups.fail_backup(job, "disk full")

      assert has_element?(view, "#backup-job-#{job.id} .hl-pill", "Failed")
      assert has_element?(view, "#backup-job-#{job.id}-failure")
    end

    test "Back up now says the run is queued, then running, then is ready again", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "backups")

      assert has_element?(view, "#backup-now:not([disabled])", "Back up now")
      refute has_element?(view, "#backup-now[phx-hook]")

      view |> element("#backup-now") |> render_click()

      assert has_element?(view, "#backup-now[disabled]", "Backup queued")
      refute has_element?(view, "#backup-now", "Backed up")

      [job] = Backups.list_backup_jobs_for_deployment(dep.id)
      {:ok, job} = Backups.start_backup(job)
      assert has_element?(view, "#backup-now[disabled]", "Backing up…")

      {:ok, _job} = Backups.fail_backup(job, "disk full")
      assert has_element?(view, "#backup-now:not([disabled])", "Back up now")
    end

    test "a run scheduled for later does not hold the button", %{conn: conn, deployment: dep} do
      insert(:backup_job,
        deployment: dep,
        status: :pending,
        scheduled_at: DateTime.add(DateTime.utc_now(), 1, :day)
      )

      view = open(conn, dep, "backups")

      assert has_element?(view, "#backup-now:not([disabled])", "Back up now")
    end

    test "another deployment's run does not appear", %{conn: conn, deployment: dep} do
      other =
        insert(:deployment,
          tenant: dep.tenant,
          app_template: insert(:app_template),
          status: :running
        )

      view = open(conn, dep, "backups")

      {:ok, job} =
        Backups.create_backup_job(%{deployment_id: other.id, scheduled_at: DateTime.utc_now()})

      assert has_element?(view, "#backups-empty")
      refute has_element?(view, "#backup-job-#{job.id}")
    end
  end

  describe "saving the Volumes editor keeps what it does not show" do
    setup do
      template =
        insert(:app_template,
          name: "plex",
          slug: "plex",
          volumes: [
            %{
              "container_path" => "/transcode",
              "description" => "Scratch space",
              "optional" => true
            },
            %{
              "container_path" => "/movies",
              "source" => "/media/Movies",
              "type" => "bind",
              "description" => "Movie library"
            }
          ]
        )

      deployment =
        insert(:deployment,
          tenant: insert(:tenant),
          app_template: template,
          status: :running,
          external_id: "container_volumes"
        )

      %{deployment: deployment}
    end

    defp saved_volume(deployment, path) do
      Deployments.get_deployment!(deployment.id).volumes_override
      |> Enum.find(&(&1["container_path"] == path))
    end

    test "an optional mount stays optional", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "volumes")
      view |> element("#volumes-edit") |> render_click()
      view |> form("#volumes-form") |> render_submit()

      assert saved_volume(dep, "/transcode")["optional"] == true
    end

    test "an optional mount stays optional through an edit of another field", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "volumes")
      view |> element("#volumes-edit") |> render_click()

      view
      |> form("#volumes-form", volumes: %{"0" => %{"description" => "Transcoder scratch"}})
      |> render_change()

      view |> form("#volumes-form") |> render_submit()

      saved = saved_volume(dep, "/transcode")
      assert saved["optional"] == true
      assert saved["description"] == "Transcoder scratch"
    end

    test "a folder mount keeps its description", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "volumes")
      view |> element("#volumes-edit") |> render_click()
      view |> form("#volumes-form") |> render_submit()

      assert saved_volume(dep, "/movies")["description"] == "Movie library"
    end

    test "a folder mount's description can be edited", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "volumes")
      view |> element("#volumes-edit") |> render_click()

      assert has_element?(view, "#volume-row-1-description[value='Movie library']")

      view
      |> form("#volumes-form", volumes: %{"1" => %{"description" => "Films"}})
      |> render_submit()

      assert saved_volume(dep, "/movies")["description"] == "Films"
    end
  end

  describe "the Settings tab's edit mode can be left without saving" do
    setup do
      deployment =
        insert(:deployment,
          tenant: insert(:tenant),
          app_template: insert(:app_template),
          status: :running,
          external_id: "container_settings"
        )

      %{deployment: deployment}
    end

    test "Cancel ends editing when nothing changed", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "settings")
      view |> element("#settings-edit") |> render_click()

      refute has_element?(view, "#settings-savebar")
      refute has_element?(view, "#settings-edit")

      view |> element("#settings-header #settings-cancel") |> render_click()

      assert has_element?(view, "#settings-header #settings-edit")
      refute has_element?(view, "#settings-cancel")
    end

    test "Cancel drops an edit and ends editing", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "settings")
      view |> element("#settings-edit") |> render_click()

      view
      |> form("#settings-form", settings: %{"replicas" => "3"})
      |> render_change()

      assert has_element?(view, "#settings-savebar")

      view |> element("#settings-cancel") |> render_click()

      refute has_element?(view, "#settings-savebar")
      assert has_element?(view, "#settings-edit")

      view |> element("#settings-edit") |> render_click()
      refute has_element?(view, "#settings-savebar")
    end
  end

  describe "the Settings tab counts a backend protocol change" do
    setup do
      deployment =
        insert(:deployment,
          tenant: insert(:tenant),
          app_template:
            insert(:app_template,
              name: "code-server",
              slug: "code-server",
              ports: [%{"internal" => 8443, "role" => "web"}],
              exposure_mode: :public
            ),
          domain: "code.example.com",
          routed_port: 8443,
          status: :running,
          external_id: "code-1"
        )

      %{deployment: deployment}
    end

    test "choosing HTTPS alone shows the save bar with it", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "settings")
      view |> element("#settings-edit") |> render_click()

      refute has_element?(view, "#settings-savebar")

      view
      |> form("#settings-form", settings: %{"backend_scheme" => "https"})
      |> render_change()

      assert has_element?(view, "#settings-savebar", "Backend protocol")
    end
  end
end
