defmodule HomelabWeb.BackupScheduleLiveTest do
  @moduledoc """
  The schedule and retention controls, and every backup time, as the pages show them.

  The app's Backups tab turns its daily backup on or off at a time of day, which the form
  submits as UTC, and its header says the schedule in force. The Backups page shows each
  app's schedule, what started each run, and a backup retention could not delete.
  Settings › Backups holds the two retention counts. Times are `<time>` elements with
  the UTC instant, which the browser shows in the viewer's own zone.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups
  alias Homelab.Backups.BackupSchedule
  alias Homelab.Backups.Retention
  alias Homelab.Settings

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    template = insert(:app_template, name: "Plex")

    deployment =
      insert(:deployment, app_template: template, status: :running, external_id: "sched_c")

    {:ok, deployment: deployment}
  end

  defp open_tab(conn, deployment) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=backups")
    view
  end

  # In the browser the time input's hook writes the viewer's pick, converted to UTC, into
  # the hidden `schedule[time_utc]` field; here the form is submitted with that value.
  defp submit_schedule(view, enabled, time_utc) do
    view
    |> element("#backup-schedule-form")
    |> render_submit(%{schedule: %{enabled: enabled, time_utc: time_utc}})
  end

  defp schedule(deployment), do: Homelab.Repo.get_by(BackupSchedule, deployment_id: deployment.id)

  describe "the Backups tab" do
    test "says scheduled backups are off until they are turned on", %{
      conn: conn,
      deployment: deployment
    } do
      view = open_tab(conn, deployment)

      assert has_element?(view, "#backups-schedule", "Scheduled backups off")
      assert has_element?(view, "#backup-schedule-form")
      refute has_element?(view, "#backup-schedule-enabled[checked]")
    end

    test "turning the schedule on stores the UTC time and the header shows it", %{
      conn: conn,
      deployment: deployment
    } do
      view = open_tab(conn, deployment)

      submit_schedule(view, "true", "04:30")

      stored = schedule(deployment)
      assert stored.enabled
      assert stored.time_of_day == ~T[04:30:00]

      iso = DateTime.to_iso8601(stored.next_run_at)

      assert has_element?(view, "#backups-schedule", "Daily at")

      assert has_element?(
               view,
               "#backups-schedule time#backups-schedule-time[datetime='#{iso}'][data-format='time'][phx-hook]"
             )

      assert has_element?(view, "#backup-schedule-enabled[checked]")
      assert has_element?(view, "#backup-schedule-time[data-utc='04:30'][phx-hook]")
    end

    test "turning it off stops it", %{conn: conn, deployment: deployment} do
      {:ok, _} = Backups.put_schedule(deployment.id, %{enabled: true, time_of_day: ~T[04:30:00]})
      view = open_tab(conn, deployment)

      submit_schedule(view, "false", "04:30")

      refute schedule(deployment).enabled
      assert schedule(deployment).next_run_at == nil
      assert has_element?(view, "#backups-schedule", "Scheduled backups off")
    end

    test "a time that isn't HH:MM is refused and nothing is stored", %{
      conn: conn,
      deployment: deployment
    } do
      view = open_tab(conn, deployment)

      submit_schedule(view, "true", "")

      assert has_element?(view, "#flash-error", "Choose the time of day the backup runs.")
      assert schedule(deployment) == nil
    end

    test "shows the retention counts in force", %{conn: conn, deployment: deployment} do
      keys = Retention.settings_keys()
      Settings.set(keys.daily, "3", category: "backups")
      Settings.set(keys.weekly, "1", category: "backups")

      on_exit(fn ->
        Settings.evict(keys.daily)
        Settings.evict(keys.weekly)
      end)

      view = open_tab(conn, deployment)

      assert has_element?(
               view,
               "#backup-schedule-retention",
               "Newest of each of the last 3 days and 1 week"
             )
    end

    test "a schedule changed elsewhere shows on an open tab", %{
      conn: conn,
      deployment: deployment
    } do
      view = open_tab(conn, deployment)

      {:ok, _} = Backups.put_schedule(deployment.id, %{enabled: true, time_of_day: ~T[02:00:00]})

      assert has_element?(view, "#backups-schedule", "Daily at")
    end

    test "the last backup and each run's start are times in the viewer's zone", %{
      conn: conn,
      deployment: deployment
    } do
      job =
        insert(:backup_job,
          deployment: deployment,
          status: :completed,
          manifest: backup_manifest(deployment),
          trigger: :scheduled,
          started_at: ~U[2026-12-15 04:07:00Z],
          completed_at: ~U[2026-12-15 04:14:00Z]
        )

      view = open_tab(conn, deployment)

      assert has_element?(view, "#backups-last time[datetime='2026-12-15T04:14:00Z']")
      assert has_element?(view, "#backup-job-#{job.id}-started[datetime='2026-12-15T04:07:00Z']")
      assert has_element?(view, "#backup-job-#{job.id}-trigger", "Schedule")
    end

    test "a member sees the schedule but not its controls", %{conn: conn, deployment: deployment} do
      {:ok, _} = Backups.put_schedule(deployment.id, %{enabled: true, time_of_day: ~T[04:30:00]})
      conn = log_in_user(conn, insert(:user, role: :member))

      view = open_tab(conn, deployment)

      assert has_element?(view, "#backups-schedule", "Daily at")
      refute has_element?(view, "#backup-schedule-form")

      render_hook(view, "save_backup_schedule", %{
        "schedule" => %{"enabled" => "false", "time_utc" => "01:00"}
      })

      assert schedule(deployment).enabled
      assert schedule(deployment).time_of_day == ~T[04:30:00]
    end
  end

  describe "the Backups page" do
    test "shows each app's schedule in the coverage table", %{
      conn: conn,
      deployment: scheduled
    } do
      off = insert(:deployment, app_template: insert(:app_template, name: "Radarr"))

      {:ok, stored} =
        Backups.put_schedule(scheduled.id, %{enabled: true, time_of_day: ~T[04:30:00]})

      {:ok, view, _html} = live(conn, ~p"/backups")

      assert has_element?(view, "#coverage-#{scheduled.id}-schedule", "Daily at")

      assert has_element?(
               view,
               "#coverage-#{scheduled.id}-schedule time[datetime='#{DateTime.to_iso8601(stored.next_run_at)}']"
             )

      assert has_element?(view, "#coverage-#{off.id}-schedule", "Off")
    end

    test "says what started each run, and when retention couldn't delete one", %{
      conn: conn,
      deployment: deployment
    } do
      manual = insert(:backup_job, deployment: deployment, status: :completed, trigger: :manual)

      blocked =
        insert(:backup_job,
          deployment: deployment,
          status: :completed,
          trigger: :scheduled,
          scheduled_at: ~U[2026-12-10 04:00:00Z],
          prune_blocked: "Its archive is not at the configured destination (Local disk)."
        )

      {:ok, view, _html} = live(conn, ~p"/backups")

      assert has_element?(view, "#backup-trigger-#{manual.id}", "Back up now")
      assert has_element?(view, "#backup-trigger-#{blocked.id}", "Schedule")

      assert has_element?(
               view,
               "#backup-kept-#{blocked.id}",
               "Retention can't delete this backup: Its archive is not at the configured destination"
             )

      refute has_element?(view, "#backup-kept-#{manual.id}")
      assert has_element?(view, "#backup-created-#{blocked.id}[datetime='2026-12-10T04:00:00Z']")
    end
  end

  describe "Settings › Backups" do
    setup do
      keys = Retention.settings_keys()

      on_exit(fn ->
        Settings.evict(keys.daily)
        Settings.evict(keys.weekly)
      end)

      {:ok, keys: keys}
    end

    test "shows the counts in force, 7 and 4 until changed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=backups")

      assert has_element?(view, "#retention-keep-daily[value='7']")
      assert has_element?(view, "#retention-keep-weekly[value='4']")
    end

    test "saves both counts", %{conn: conn, keys: keys} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=backups")

      view
      |> form("#settings-form", %{retention: %{keep_daily: "5", keep_weekly: "0"}})
      |> render_submit()

      assert Settings.get(keys.daily) == "5"
      assert Settings.get(keys.weekly) == "0"
      assert Retention.keep_counts() == %{daily: 5, weekly: 0}
      assert has_element?(view, "#retention-keep-daily[value='5']")
    end

    test "refuses a daily count under 1 and saves neither", %{conn: conn, keys: keys} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=backups")

      view
      |> form("#settings-form", %{retention: %{keep_daily: "0", keep_weekly: "2"}})
      |> render_submit()

      assert has_element?(
               view,
               "#flash-error",
               "Daily backups kept must be a whole number of at least 1."
             )

      assert Settings.get(keys.daily) == nil
      assert Settings.get(keys.weekly) == nil
    end
  end
end
