defmodule Homelab.Backups.UnfinishedTest do
  @moduledoc """
  What a run that died had written is taken away again, and never looks like a backup.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Instance, Keys, TargetConfig, Unfinished}
  alias Homelab.Backups.Instance.Backup
  alias Homelab.Backups.Targets.{LocalDisk, S3}
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.FakeS3
  alias Homelab.HeldRequests
  alias Homelab.Services.ActivityLog
  alias Homelab.Settings

  @moduletag :capture_log

  @runs Homelab.Backups.RunSupervisor

  # A store that never answers the first part of an upload to `folder`, so a run can be
  # caught there.
  defp hold_parts!(folder) do
    held = HeldRequests.open()
    s3 = FakeS3.start!(bypass: held.bypass)
    FakeS3.configure!(s3)

    HeldRequests.hold(
      held,
      "PUT",
      "/backups/hiab/#{folder}/:key",
      &Plug.Conn.resp(&1, 500, "released")
    )

    # The run is killed, its connection closes, and the server ends the handler with it,
    # which Bypass otherwise reports as a failure.
    Bypass.pass(held.bypass)
    s3
  end

  defp kill_while_writing(run) do
    runner = Task.Supervisor.async_nolink(@runs, run)
    assert_receive {:request_held, _handler}, 5_000
    Process.exit(runner.pid, :kill)
    ref = runner.ref
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}
  end

  # What follows a run that died is a task.
  defp await_tasks do
    for pid <- Task.Supervisor.children(@runs) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end
  end

  defp recovery_key do
    {:ok, key} = Keys.read()
    key
  end

  defp files(root),
    do: root |> Path.join("*/**") |> Path.wildcard() |> Enum.filter(&File.regular?/1)

  # A run that has written a part of its archive to the local destination when HIAB stops.
  defp cut_off_locally!(run, keys, %{backup_root: root}) do
    config = %{root: root}
    :ok = Unfinished.note(run, LocalDisk, config, keys)
    {:ok, handle} = LocalDisk.open(config, List.last(keys))
    {:ok, _handle} = LocalDisk.write(handle, "a part of an archive")
    assert [_part] = files(root)
  end

  describe "a backup of HIAB" do
    setup do
      target = BackupTarget.configure_local(daemon: false)
      DumpDaemon.use!("a dump of a database")
      :ok = Keys.mark_escrowed()
      on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
      start_supervised!({Task.Supervisor, name: @runs})
      target
    end

    defp start_run! do
      {:ok, backup} = Instance.request_backup()
      {:ok, running} = Instance.start_run(backup)
      running
    end

    test "killed while it uploads leaves neither parts nor an object" do
      s3 = hold_parts!("_homelab")
      %{id: id} = running = start_run!()
      kill_while_writing(fn -> Instance.run(running) end)

      assert ["hiab/_homelab/" <> _] = FakeS3.uploads(s3)
      assert Backups.repo_snapshots() == {:ok, []}

      {:ok, _} = Instance.fail_abandoned_run(id, :killed)
      await_tasks()

      assert FakeS3.uploads(s3) == []
      assert FakeS3.keys(s3) == []
      assert %{status: :failed, unfinished: nil} = Repo.get(Backup, id)
    end

    test "cut off by a restart leaves nothing in the folder", target do
      %{id: id} = running = start_run!()
      key = "_homelab/20261201T040000Z-1-0a0b0c0d"
      cut_off_locally!(running, [key <> ".manifest", key], target)

      assert Backups.repo_snapshots() == {:ok, []}
      assert Instance.stored(LocalDisk, %{root: target.backup_root}, recovery_key()) == {:ok, []}

      [_failed] = Instance.fail_interrupted_runs()
      await_tasks()

      assert files(target.backup_root) == []
      assert %{status: :failed, unfinished: nil} = Repo.get(Backup, id)
    end

    test "that could not be taken away is not listed, and the next one tries again" do
      s3 = FakeS3.start!()
      FakeS3.configure!(s3)

      FakeS3.refuse(s3, fn method, key ->
        method == "DELETE" or String.ends_with?(key, ".manifest")
      end)

      {:ok, %{id: id, status: :failed}} = Instance.run(start_run!())

      assert ["hiab/_homelab/" <> _] = FakeS3.keys(s3)
      assert Backups.repo_snapshots() == {:ok, []}
      assert Enum.any?(ActivityLog.recent(), &(&1.message =~ "An unfinished backup could not"))

      FakeS3.refuse(s3, fn _method, _key -> false end)
      {:ok, %{status: :completed, archive_key: key, unfinished: nil}} = Instance.run(start_run!())

      assert FakeS3.keys(s3) == ["hiab/#{key}", "hiab/#{key}.manifest"]
      assert Repo.get(Backup, id).unfinished == nil
      assert {:ok, [%{key: ^key}]} = Backups.repo_snapshots()
    end

    test "is left at another destination until that is the one again", target do
      %{id: id} = running = start_run!()
      cut_off_locally!(running, ["_homelab/one"], target)

      FakeS3.start!() |> FakeS3.configure!()
      [_failed] = Instance.fail_interrupted_runs()
      await_tasks()
      assert [_part] = files(target.backup_root)
      assert Repo.get(Backup, id).unfinished

      {:ok, _} = Settings.set(TargetConfig.settings_keys().kind, "local_disk")
      {:ok, %{status: :completed}} = Instance.run(start_run!())
      assert Repo.get(Backup, id).unfinished == nil
      refute Enum.any?(files(target.backup_root), &(&1 =~ "/one"))
    end
  end

  describe "a backup of an app" do
    setup do
      target = BackupTarget.configure_local()
      start_supervised!({Task.Supervisor, name: @runs})
      deployment = insert(:deployment, app_template: insert(:app_template, slug: "notes"))
      BackupTarget.seed_service!("notes", %{"a.txt" => "data"})
      job = insert(:backup_job, deployment: deployment, status: :pending)
      Map.merge(target, %{deployment: deployment, job: job})
    end

    test "killed while it uploads leaves no parts", %{job: job} do
      s3 = hold_parts!("notes")
      kill_while_writing(fn -> Backups.execute_backup(job) end)
      assert ["hiab/notes/" <> _] = FakeS3.uploads(s3)

      {:ok, _} = Backups.fail_abandoned_run(job.id, :killed)
      await_tasks()

      assert FakeS3.uploads(s3) == []
      assert %{status: :failed, unfinished: nil} = Repo.get(BackupJob, job.id)
    end

    test "cut off by a restart leaves nothing in the folder", %{job: job} = target do
      {:ok, running} = Backups.start_backup(job)
      cut_off_locally!(running, ["notes/20261201T040000Z-1-0a0b0c0d"], target)
      assert Backups.repo_snapshots() == {:ok, []}

      [_failed] = Backups.fail_interrupted_runs()
      await_tasks()

      assert files(target.backup_root) == []
      assert Repo.get(BackupJob, job.id).unfinished == nil
    end

    test "that completes is noted as finished", %{job: job} do
      assert {:ok, %{status: :completed}} = Backups.execute_backup(job)
      assert Repo.get(BackupJob, job.id).unfinished == nil
    end
  end

  describe "S3" do
    test "ends only the uploads of the key that is discarded" do
      s3 = FakeS3.start!()
      for key <- ["notes/1", "notes/1.manifest"], do: {:ok, _} = S3.open(s3, key)

      assert S3.discard(s3, "notes/1") == :ok
      assert FakeS3.uploads(s3) == ["hiab/notes/1.manifest"]
      assert S3.discard(s3, "notes/1") == :ok
    end

    test "says why an upload could not be ended" do
      s3 = FakeS3.start!()
      {:ok, _} = S3.open(s3, "notes/1")

      FakeS3.refuse(s3, fn method, _key -> method == "DELETE" end)
      assert {:error, {:abort_failed, 403, _}} = S3.discard(s3, "notes/1")
      FakeS3.refuse(s3, fn method, _key -> method == "GET" end)
      assert {:error, {:list_uploads_failed, 403, _}} = S3.discard(s3, "notes/1")
    end
  end
end
