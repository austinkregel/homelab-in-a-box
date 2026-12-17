defmodule Homelab.Services.BackupSchedulerTest do
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.BackupTarget
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor

  setup do
    template = insert(:app_template, slug: "scheduled")
    BackupTarget.configure_local()
    BackupTarget.seed_service!("scheduled", %{"a.txt" => "data"})
    %{template: template}
  end

  describe "init/1" do
    test "starts with default state" do
      start_supervised!({BackupScheduler, enabled: false})
      status = BackupScheduler.status()

      assert status.last_check_at == nil
      assert status.jobs_dispatched == 0
    end
  end

  describe "backup scheduling" do
    # The case this whole surface exists for: a scheduled run fails with nobody
    # watching a flash. The work happens in a task under the backup run supervisor, so
    # the notification has to escape a process the scheduler does not block on.
    test "a failing scheduled backup reaches an admin" do
      admin = insert(:user, role: :admin)
      deployment = insert(:deployment)
      past = DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)
      insert(:backup_job, deployment: deployment, scheduled_at: past, status: :pending)

      Phoenix.PubSub.subscribe(Homelab.PubSub, "notifications:#{admin.id}")

      # No destination configured, so the run fails for a reason the operator can act on.
      BackupTarget.unconfigure()

      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      BackupScheduler.check_now()

      assert_receive {:notification, notification}, 5_000
      assert notification.title =~ "Backup failed"
      assert notification.body =~ "destination"
      assert notification.link == "/deployments/#{deployment.id}?tab=backups"
    end

    test "dispatches due backup jobs" do
      deployment = insert(:deployment)
      past = DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)
      insert(:backup_job, deployment: deployment, scheduled_at: past, status: :pending)

      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      check_now_and_wait()

      status = BackupScheduler.status()
      assert status.jobs_dispatched == 1

      await_runs()
    end

    test "does not dispatch future backup jobs" do
      deployment = insert(:deployment)
      future = DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.truncate(:second)
      insert(:backup_job, deployment: deployment, scheduled_at: future, status: :pending)

      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      check_now_and_wait()

      status = BackupScheduler.status()
      assert status.jobs_dispatched == 0
    end
  end

  describe "handle_info :check_schedules" do
    test "does not crash the GenServer" do
      pid = start_supervised!({BackupScheduler, enabled: false})
      send(pid, :check_schedules)
      _ = :sys.get_state(pid)
      assert Process.alive?(pid)
    end
  end

  describe "status/0 shape" do
    test "returns map with expected keys" do
      start_supervised!({BackupScheduler, enabled: false})
      status = BackupScheduler.status()

      assert is_map(status)
      assert Map.has_key?(status, :last_check_at)
      assert Map.has_key?(status, :jobs_dispatched)
      assert Map.has_key?(status, :interval)
      assert Map.has_key?(status, :enabled)
      assert status.enabled == false
    end
  end

  # `check_now/0` is a cast whose handler sends `:check_schedules` to the scheduler
  # itself. The first `:sys.get_state/1` returns once the cast is handled, which puts
  # `:check_schedules` in the mailbox ahead of the second; that one returns once the
  # check has dispatched every due job.
  defp check_now_and_wait do
    BackupScheduler.check_now()
    _ = :sys.get_state(BackupScheduler)
    _ = :sys.get_state(BackupScheduler)
    :ok
  end

  # Waits for every run the scheduler is still watching to end, so none is cut off
  # mid-write when the test stops the supervisor.
  defp await_runs do
    %{runs: runs} = :sys.get_state(BackupScheduler)

    Enum.each(runs, fn {_ref, %{pid: pid}} ->
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end)
  end
end
