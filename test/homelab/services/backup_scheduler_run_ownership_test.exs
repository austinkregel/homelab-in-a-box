defmodule Homelab.Services.BackupSchedulerRunOwnershipTest do
  @moduledoc """
  The scheduler fails a job only for the run that started it.

  Each check dispatches every job that is `:pending` when it reads them, so a check that
  reads a job before the run dispatched by the previous check has started it dispatches
  that job a second time. The second run finds the job started and leaves it, but if it
  exits abnormally before that, its :DOWN used to fail the job by id while the first run
  was still writing the archive.

  The test forces that ordering. The job is set back to `:pending` while the first run
  is writing, which is what the second check reads in the race. A trigger refuses the
  second run's start, so it exits before starting. Before the scheduler handles that
  exit, a debug hook installed in the scheduler puts the job back to `:running`, as the
  first run had it.
  """
  use Homelab.DataCase, async: false

  import Ecto.Query
  import Homelab.Factory

  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.Failure
  alias Homelab.Backups.TargetConfig
  alias Homelab.BackupTarget
  alias Homelab.Services.ActivityLog
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.BackupSupervisor
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    BackupTarget.configure_local()
    :ok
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
        :release -> Plug.Conn.resp(conn, 403, "released")
      end
    end)

    Bypass.pass(bypass)
  end

  defp set_status(job_id, status) do
    {1, _} = Repo.update_all(from(b in BackupJob, where: b.id == ^job_id), set: [status: status])
  end

  # Changed inside the test's sandbox transaction, so the trigger is rolled back with it.
  defp refuse_starts do
    Repo.query!("""
    CREATE FUNCTION refuse_backup_start() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'start refused';
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_backup_start BEFORE UPDATE ON backup_jobs
    FOR EACH ROW WHEN (OLD.status = 'pending' AND NEW.status = 'running')
    EXECUTE FUNCTION refuse_backup_start()
    """)
  end

  test "a second run of a job that exits before starting it leaves the run writing it alone" do
    template = insert(:app_template, slug: "double-dispatch", name: "Paperless")
    deployment = insert(:deployment, app_template: template)
    BackupTarget.seed_service!("double-dispatch", %{"a.txt" => "data"})
    hold_uploads("double-dispatch")

    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
    job = insert(:backup_job, deployment: deployment, scheduled_at: past, status: :pending)

    start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
    scheduler = Process.whereis(BackupScheduler)

    BackupScheduler.check_now()
    assert_receive {:upload_started, handler}, 5_000
    on_exit(fn -> send(handler, :release) end)
    [writer] = Task.Supervisor.children(Homelab.Backups.RunSupervisor)
    assert Repo.get!(BackupJob, job.id).status == :running

    set_status(job.id, :pending)
    refuse_starts()

    test = self()

    restore_running = fn
      :armed, {:in, {:DOWN, _ref, :process, pid, _reason}}, _state when pid != writer ->
        Repo.query!("DROP TRIGGER refuse_backup_start ON backup_jobs")
        set_status(job.id, :running)
        send(test, {:second_run_exited, pid})
        :done

      :armed, _event, _state ->
        :armed
    end

    :ok = :sys.install(scheduler, {restore_running, :armed})
    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

    BackupScheduler.check_now()
    assert_receive {:second_run_exited, second_run}, 5_000
    assert second_run != writer
    _ = :sys.get_state(scheduler)

    assert Repo.get!(BackupJob, job.id).status == :running
    assert Task.Supervisor.children(Homelab.Backups.RunSupervisor) |> Enum.member?(writer)

    assert_receive {:activity_event,
                    %{
                      level: :error,
                      message:
                        "A run of the backup of Paperless stopped before it started: " <> reason
                    }},
                   5_000

    assert reason =~ "start refused"

    # The first run finishes its write and records its own outcome: the destination
    # refuses its upload.
    writer_ref = Process.monitor(writer)
    send(handler, :release)
    assert_receive {:DOWN, ^writer_ref, :process, ^writer, :normal}, 5_000

    finished = Repo.get!(BackupJob, job.id)
    assert finished.status == :failed

    refute Failure.from_message(finished.error_message).summary ==
             "The process running this backup stopped before it finished."
  end
end
