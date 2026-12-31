defmodule Homelab.Services.BackupSchedulerTest do
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Backups
  alias Homelab.Backups.RestoreRun
  alias Homelab.BackupTarget
  alias Homelab.Mocks.Orchestrator
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor
  alias Homelab.Settings

  @moduletag :capture_log

  setup :set_mox_global

  setup do
    BackupTarget.configure_local()
    :ok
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

  describe "the check timer" do
    # "Back up now" asks for a check. Each one used to start another timer that then
    # checked every five minutes for as long as HIAB ran.
    test "a check that was asked for does not repeat itself" do
      pid = start_supervised!({BackupScheduler, enabled: false, interval: 1})
      test = self()

      report = fn
        test, {:in, :check_schedules}, _state -> send(test, :checked) && test
        test, _event, _state -> test
      end

      :ok = :sys.install(pid, {report, test})
      BackupScheduler.check_now()
      assert_receive :checked, 1_000
      refute_receive :checked, 50
    end

    test "the timer checks, and arms itself again" do
      start_supervised!({BackupSupervisor, enabled: false, interval: 1})
      pid = Process.whereis(BackupScheduler)
      :erlang.trace(pid, true, [:receive])
      send(pid, :tick)

      for _ <- 1..3, do: assert_receive({:trace, ^pid, :receive, :tick}, 1_000)
      assert BackupScheduler.status().last_check_at
    end
  end

  describe "looking at the destination" do
    setup do
      deployment = insert(:deployment)
      BackupTarget.seed_service!(deployment.app_template.slug, %{"a" => "data"})
      {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
      Repo.delete!(job)
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic())
      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      %{job: job}
    end

    defp tick do
      send(BackupScheduler, :tick)
      :sys.get_state(BackupScheduler)
    end

    defp looked(%{look: ref}) when is_reference(ref) do
      for pid <- Task.Supervisor.children(Homelab.Backups.RunSupervisor) do
        down = Process.monitor(pid)
        assert_receive {:DOWN, ^down, :process, ^pid, _reason}, 5_000
      end

      :sys.get_state(BackupScheduler)
    end

    test "is done by the first check, and then once an hour", %{job: job} do
      state = tick() |> looked()
      assert %{look: nil, looked_at: %DateTime{} = looked_at} = state
      assert [%{archive_key: key}] = Repo.all(Homelab.Backups.BackupJob)
      assert key == job.archive_key

      assert %{look: nil, looked_at: ^looked_at} = tick()

      hour_ago = DateTime.add(looked_at, -3600)
      :sys.replace_state(BackupScheduler, &%{&1 | looked_at: hour_ago})
      assert %{looked_at: later} = tick() |> looked()
      assert DateTime.after?(later, hour_ago)
    end

    test "asks administrators for a confirmation of the recovery key that HIAB waits for" do
      admin = insert(:user, role: :admin)
      {:ok, _} = Settings.set("backup_recovery_key_escrowed", "true")

      on_exit(fn ->
        for key <- ~w(backup_recovery_key_escrowed backup_recovery_key_asked_again),
            do: Settings.evict(key)
      end)

      tick() |> looked()
      assert [%{user_id: id}] = Repo.all(Homelab.Notifications.Notification)
      assert id == admin.id
    end

    test "is not done by the checks that backups and the page ask for" do
      BackupScheduler.check_now()
      _ = :sys.get_state(BackupScheduler)
      assert %{look: nil, looked_at: nil} = :sys.get_state(BackupScheduler)
    end
  end

  describe "running restores and backups" do
    # A run holds a few frames of its archive in memory, so only so many go at once.
    test "two at a time, restores first, the rest as places come free" do
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic())
      test = self()

      for n <- 1..3 do
        deployment = insert(:deployment, external_id: "app#{n}", status: :running)
        BackupTarget.seed_service!(deployment.app_template.slug, %{"a" => "#{n}"})

        insert(:backup_job,
          deployment: deployment,
          scheduled_at: past,
          status: :pending
        )
      end

      # Each run waits here, with its app held, until the test lets it go on.
      stub(Orchestrator, :pause_record, fn id ->
        send(test, {:paused, id, self()})

        receive do
          :go_on -> {:error, :stop_here}
        end
      end)

      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      BackupScheduler.check_now()

      assert_receive {:paused, first, first_run}, 5_000
      assert_receive {:paused, second, second_run}, 5_000
      check_now_and_wait()
      refute_received {:paused, _id, _run}
      assert BackupScheduler.status().jobs_dispatched == 2

      send(first_run, :go_on)
      assert_receive {:paused, third, third_run}, 5_000
      assert Enum.sort([first, second, third]) == ["app1", "app2", "app3"]

      for run <- [second_run, third_run], do: send(run, :go_on)
      await_runs()
    end

    test "a restore that was asked for is run, ahead of a backup due before it" do
      deployment = insert(:deployment)
      BackupTarget.seed_service!(deployment.app_template.slug, %{"a" => "b"})
      {:ok, done} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
      {:ok, restore} = Backups.request_restore(done.id)

      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic())
      BackupScheduler.check_now()

      assert await_restore(restore.id).status == :completed
    end

    test "a restore whose process is killed ends failed, and the app is given back" do
      admin = insert(:user, role: :admin)
      deployment = insert(:deployment, external_id: "app", status: :running)
      BackupTarget.seed_service!(deployment.app_template.slug, %{"a" => "b"})
      {:ok, done} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
      {:ok, restore} = Backups.request_restore(done.id)
      test = self()

      stub(Orchestrator, :pause, fn _record ->
        send(test, {:pausing, self()})
        Process.sleep(:infinity)
      end)

      stub(Orchestrator, :resume, fn %{"id" => "app"} -> send(test, :resumed) && :ok end)

      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic())
      Phoenix.PubSub.subscribe(Homelab.PubSub, "notifications:#{admin.id}")
      BackupScheduler.check_now()

      assert_receive {:pausing, run}, 5_000
      Process.exit(run, :kill)

      assert await_restore(restore.id).status == :failed
      assert_receive {:notification, %{title: "Restore failed: " <> _}}, 5_000
      assert_receive :resumed, 5_000
    end

    defp await_restore(id) do
      case Repo.get!(RestoreRun, id) do
        %{status: status} = restore when status in [:completed, :failed] ->
          restore

        _ ->
          assert_receive {:backup_job_changed, _deployment_id}, 5_000
          await_restore(id)
      end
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
