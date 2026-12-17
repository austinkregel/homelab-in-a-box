defmodule Homelab.Backups.RunLifecycleTest do
  @moduledoc """
  A backup run ends as completed or failed, never stuck at `:running`.

  A job only leaves `:running` when the process running it records an outcome. When
  that process died first (killed, crashed, or taken down with the app), nothing ever
  wrote one: `list_due_backups/1` only picks up `:pending`, and the deployment page
  disables Back up now while any job is `:running`, so the button stayed disabled
  for good. And two starters of one pending job both ran it.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.Failure
  alias Homelab.Backups.TargetConfig
  alias Homelab.BackupTarget
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    BackupTarget.configure_local()
    :ok
  end

  defp start_backups do
    start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
  end

  defp summary(job_id) do
    job = Repo.get!(BackupJob, job_id)
    {job.status, Failure.from_message(job.error_message).summary}
  end

  # An S3 destination whose first request is held open until the test lets it go, so a
  # run can be caught in the middle of writing.
  defp hold_uploads(slug) do
    bypass = Bypass.open()
    keys = TargetConfig.settings_keys()
    test = self()

    settings = [
      {keys.kind, "s3"},
      {keys.s3.endpoint, "http://localhost:#{bypass.port}"},
      {keys.s3.bucket, "b"},
      {keys.s3.access_key_id, "key"},
      {keys.s3.secret_access_key, "secret"}
    ]

    for {key, value} <- settings, do: Settings.set(key, value, category: "backups")

    on_exit(fn ->
      for {key, _value} <- settings, do: Settings.evict(key)
    end)

    Bypass.stub(bypass, "POST", "/b/#{slug}/:stamp", fn conn ->
      send(test, {:upload_started, self()})

      receive do
        :release -> Plug.Conn.resp(conn, 500, "released")
      end
    end)

    # The run holding this request open is killed, which closes its connection, and
    # the server shuts the handler down with it. Bypass reports a handler that exited as
    # a failure of the test; here that exit is the point.
    Bypass.pass(bypass)
  end

  defp running_job(slug) do
    template = insert(:app_template, slug: slug)
    deployment = insert(:deployment, app_template: template)
    BackupTarget.seed_service!(slug, %{"a.txt" => "data"})
    hold_uploads(slug)

    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    job = insert(:backup_job, deployment: deployment, scheduled_at: past, status: :pending)
    Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic(deployment.id))

    start_backups()
    BackupScheduler.check_now()
    assert_receive {:upload_started, handler}, 5_000
    assert Repo.get!(BackupJob, job.id).status == :running
    on_exit(fn -> send(handler, :release) end)

    job
  end

  defp await_status(job_id, status) do
    case Repo.get!(BackupJob, job_id).status do
      ^status ->
        :ok

      _other ->
        assert_receive {:backup_job_changed, _deployment_id}, 5_000
        await_status(job_id, status)
    end
  end

  test "a run whose process is killed ends failed, with why" do
    job = running_job("killed-run")

    [runner] = Task.Supervisor.children(Homelab.Backups.RunSupervisor)
    ref = Process.monitor(runner)
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^runner, :killed}

    await_status(job.id, :failed)

    assert summary(job.id) ==
             {:failed, "The process running this backup stopped before it finished."}

    assert Repo.get!(BackupJob, job.id).error_message =~ ":killed"
  end

  test "a run cut off by its scheduler going down is failed by the scheduler that replaces it" do
    job = running_job("scheduler-restart")

    [runner] = Task.Supervisor.children(Homelab.Backups.RunSupervisor)
    runner_ref = Process.monitor(runner)
    scheduler = Process.whereis(BackupScheduler)
    scheduler_ref = Process.monitor(scheduler)

    Process.exit(scheduler, :kill)

    assert_receive {:DOWN, ^scheduler_ref, :process, ^scheduler, :killed}
    # The run goes down with it, so no run outlives the process watching it.
    assert_receive {:DOWN, ^runner_ref, :process, ^runner, _reason}

    await_status(job.id, :failed)

    assert summary(job.id) ==
             {:failed, "Homelab restarted while this backup was running, so it did not finish."}
  end

  test "a job left running by a previous boot is failed when the scheduler starts" do
    deployment = insert(:deployment)
    job = insert(:backup_job, deployment: deployment, status: :running)
    finished = insert(:backup_job, deployment: deployment, status: :completed)

    start_backups()
    _ = :sys.get_state(BackupScheduler)

    assert summary(job.id) ==
             {:failed, "Homelab restarted while this backup was running, so it did not finish."}

    assert Repo.get!(BackupJob, finished.id).status == :completed
  end

  test "a run that finishes keeps its result" do
    template = insert(:app_template, slug: "finishes")
    deployment = insert(:deployment, app_template: template)
    BackupTarget.seed_service!("finishes", %{"a.txt" => "data"})
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    job = insert(:backup_job, deployment: deployment, scheduled_at: past, status: :pending)
    Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic(deployment.id))

    start_backups()
    BackupScheduler.check_now()

    await_status(job.id, :completed)
    _ = :sys.get_state(BackupScheduler)
    assert Repo.get!(BackupJob, job.id).status == :completed
  end

  describe "start_backup/1" do
    test "only one of two racing starters gets the job" do
      job = insert(:backup_job, deployment: insert(:deployment), status: :pending)
      gate = self()

      starters =
        for _ <- 1..2 do
          Task.async(fn ->
            send(gate, {:ready, self()})

            receive do
              :go -> Backups.start_backup(job)
            end
          end)
        end

      pids =
        for _ <- starters do
          assert_receive {:ready, pid}
          pid
        end

      Enum.each(pids, &send(&1, :go))
      results = Task.await_many(starters)

      assert Enum.count(results, &match?({:ok, %BackupJob{status: :running}}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, :not_pending})) == 1
    end

    test "a job that is not pending is not started" do
      deployment = insert(:deployment)

      for status <- [:running, :completed, :failed] do
        job = insert(:backup_job, deployment: deployment, status: status)
        assert Backups.start_backup(job) == {:error, :not_pending}
        assert Repo.get!(BackupJob, job.id).status == status
      end
    end

    test "execute_backup leaves a job another run started alone" do
      deployment = insert(:deployment)
      job = insert(:backup_job, deployment: deployment, status: :running)

      assert Backups.execute_backup(job) == {:error, :not_pending}
      assert Repo.get!(BackupJob, job.id).status == :running
    end
  end
end
