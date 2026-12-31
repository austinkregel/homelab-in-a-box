defmodule Homelab.Backups.DestinationTest do
  @moduledoc """
  A folder whose disk is not mounted is an empty folder of the same name. HIAB writes no
  backup into it, and takes nothing it recorded about the disk for wrong.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Phoenix.LiveViewTest

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Destination, Failure, Instance, Keys, Retention, TargetConfig}
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.BackupTarget
  alias Homelab.FakeS3
  alias Homelab.Repo
  alias Homelab.Settings

  @moduletag :capture_log
  @marks "backup_destinations_marked"

  setup do
    target = BackupTarget.configure_local()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
    deployment = insert(:deployment, app_template: insert(:app_template, slug: "notes"))
    BackupTarget.seed_service!("notes", %{"a.txt" => "data"})
    %{root: target.backup_root, config: %{root: target.backup_root}, deployment: deployment}
  end

  # The folder a disk is mounted at stays when the disk goes, with nothing in it.
  defp unmount!(root) do
    File.rename!(root, root <> ".disk")
    File.mkdir!(root)
  end

  defp mount!(root) do
    File.rm_rf!(root)
    File.rename!(root <> ".disk", root)
  end

  defp back_up!(deployment, attrs \\ []) do
    job = insert(:backup_job, [deployment: deployment, status: :pending] ++ attrs)
    {:ok, ended} = Backups.execute_backup(job)
    ended
  end

  # As an install that was last started before HIAB marked its folders.
  defp forget_mark!(root) do
    Settings.delete(@marks)
    File.rm!(Path.join(root, "HOMELAB-BACKUPS.txt"))
  end

  describe "a disk that is not mounted" do
    # No orchestrator call is expected, so stopping the app would fail the test.
    test "fails the backup, before the app is stopped and with nothing written", ctx do
      unmount!(ctx.root)
      Mox.stub(Homelab.Mocks.Orchestrator, :pause, fn _ -> flunk("The app was stopped.") end)

      assert %{status: :failed, error_message: message} = back_up!(ctx.deployment)
      described = Failure.from_message(message)
      assert described.summary =~ ctx.root
      assert described.summary =~ "may not be mounted"
      assert described.fix =~ "Mount the disk and restart HIAB."
      assert File.ls!(ctx.root) == []

      mount!(ctx.root)
      assert %{status: :completed} = back_up!(ctx.deployment)
    end

    test "fails HIAB's own backup too", ctx do
      :ok = Keys.mark_escrowed()
      on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
      unmount!(ctx.root)

      {:ok, backup} = Instance.request_backup()
      {:ok, running} = Instance.start_run(backup)
      assert {:ok, %{status: :failed, error_message: message}} = Instance.run(running)
      assert message =~ "may not be mounted"
      assert File.ls!(ctx.root) == []
    end

    test "is not a repository with nothing in it", ctx do
      back_up!(ctx.deployment)
      unmount!(ctx.root)
      assert Backups.repo_snapshots() == {:error, {:backup_disk_missing, ctx.root}}
    end

    # A backup retention cannot find is left alone from then on, and this one is only away.
    test "is no reason to give up on deleting a backup", ctx do
      {:ok, _} =
        Backups.put_schedule(ctx.deployment.id, %{enabled: true, time_of_day: ~T[03:00:00]})

      {:ok, _} = Settings.set(Retention.settings_keys().daily, "1")
      {:ok, _} = Settings.set(Retention.settings_keys().weekly, "0")

      for days <- [0, 2] do
        at = DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.truncate(:second)

        back_up!(ctx.deployment)
        |> Ecto.Changeset.change(trigger: :scheduled, completed_at: at)
        |> Repo.update!()
      end

      unmount!(ctx.root)

      assert [{:failed, _job, {:backup_disk_missing, _}}] = Retention.prune(ctx.deployment.id)
      assert Enum.all?(Repo.all(BackupJob), &is_nil(&1.prune_blocked))

      mount!(ctx.root)
      assert [{:deleted, _job}] = Retention.prune(ctx.deployment.id)
    end

    test "keeps what a run that was cut off had written until it is back", ctx do
      job = insert(:backup_job, deployment: ctx.deployment, status: :running)
      key = "notes/20261201T040000Z-1-0a0b0c0d"
      :ok = Backups.Unfinished.note(job, LocalDisk, ctx.config, [key])
      {:ok, handle} = LocalDisk.open(ctx.config, key)
      {:ok, _handle} = LocalDisk.write(handle, "a part of an archive")
      job |> Ecto.Changeset.change(status: :failed) |> Repo.update!()

      unmount!(ctx.root)
      :ok = Backups.Unfinished.discard_left(BackupJob)
      assert Repo.get(BackupJob, job.id).unfinished

      mount!(ctx.root)
      assert %{status: :completed} = back_up!(ctx.deployment)
      assert Repo.get(BackupJob, job.id).unfinished == nil
      assert Path.wildcard(Path.join(ctx.root, "**/*.partial")) == []
    end
  end

  describe "a folder from before HIAB marked them" do
    test "is known by the archives in it, and marked at the next backup", ctx do
      back_up!(ctx.deployment)
      forget_mark!(ctx.root)

      assert %{status: :completed} = back_up!(ctx.deployment)
      assert LocalDisk.marked?(ctx.config)

      unmount!(ctx.root)
      assert %{status: :failed} = back_up!(ctx.deployment)
    end

    test "is not known when there are none and HIAB recorded some", ctx do
      back_up!(ctx.deployment)
      forget_mark!(ctx.root)
      unmount!(ctx.root)

      assert Destination.for_writing() == {:error, {:backup_disk_missing, ctx.root}}
      assert %{status: :failed} = back_up!(ctx.deployment)
    end

    # HIAB before the marks wrote into it while the disk was away.
    test "is not known by the archives of a night the disk was away", ctx do
      other = insert(:deployment, app_template: insert(:app_template, slug: "photos"))
      BackupTarget.seed_service!("photos", %{"a.txt" => "data"})
      for app <- [ctx.deployment, other], do: back_up!(app)

      unmount!(ctx.root)
      {:ok, _, _} = Destination.accept()
      for app <- [ctx.deployment, other], do: %{status: :completed} = back_up!(app)
      forget_mark!(ctx.root)

      assert {:error, {:backup_disk_missing, _}} = Backups.repo_snapshots()
      refute LocalDisk.marked?(ctx.config)
      assert %{status: :failed} = back_up!(ctx.deployment)
    end

    test "is not known without the newest of one of the apps", ctx do
      gone = insert(:deployment, app_template: insert(:app_template, slug: "photos"))
      BackupTarget.seed_service!("photos", %{"a.txt" => "data"})
      back_up!(gone)
      back_up!(ctx.deployment)
      forget_mark!(ctx.root)
      File.rm_rf!(Path.join(ctx.root, "photos"))

      assert Destination.current() == {:error, {:backup_disk_missing, ctx.root}}
    end

    test "is marked when it is looked at with the newest of all in it", ctx do
      for _ <- 1..3, do: back_up!(ctx.deployment)
      forget_mark!(ctx.root)

      oldest =
        BackupJob |> Repo.all() |> Enum.min_by(& &1.id) |> Map.fetch!(:archive_key)

      File.rm_rf!(Path.join(ctx.root, oldest))

      assert {:ok, _archives} = Backups.repo_snapshots()
      assert LocalDisk.marked?(ctx.config)
    end

    test "is not marked for archives HIAB has no record of", ctx do
      back_up!(ctx.deployment)
      forget_mark!(ctx.root)
      Repo.delete_all(BackupJob)

      assert {:ok, [_ | _]} = Backups.repo_snapshots()
      refute LocalDisk.marked?(ctx.config)
    end

    test "is taken as new when nothing was ever backed up", ctx do
      forget_mark!(ctx.root)
      File.rmdir!(ctx.root)

      assert %{status: :completed} = back_up!(ctx.deployment)
      assert LocalDisk.marked?(ctx.config)
    end
  end

  describe "a folder that several mark at once" do
    # Who comes second finds the file made, or the setting written, after it looked.
    # `accept/0` asks the database nothing before it looks, which would put them in a row.
    test "is marked for each of them", ctx do
      for _ <- 1..10 do
        forget_mark!(ctx.root)

        accepts =
          for _ <- 1..8 do
            Task.async(fn ->
              receive do: (:go -> Destination.accept())
            end)
          end

        for %{pid: pid} <- accepts, do: send(pid, :go)
        assert [{:ok, LocalDisk, %{root: _}}] = accepts |> Task.await_many() |> Enum.uniq()
      end

      assert Jason.decode!(Settings.get(@marks)) == [TargetConfig.place(ctx.config)]
    end

    for {what, make} <- [
          {"link", quote(do: &File.ln_s!("/nowhere", &1))},
          {"folder", quote(do: &File.mkdir!/1)}
        ] do
      test "is not marked when a #{what} has the file's name", ctx do
        forget_mark!(ctx.root)
        unquote(make).(Path.join(ctx.root, "HOMELAB-BACKUPS.txt"))
        assert Destination.claim() == {:error, {:target_unavailable, :eexist}}
        assert Settings.get(@marks) == nil
      end
    end
  end

  test "S3 has nothing to mark" do
    s3 = FakeS3.start!()
    FakeS3.configure!(s3)
    assert {:ok, _, _} = Destination.claim()
    assert FakeS3.keys(s3) == []
  end

  describe "in Settings" do
    setup %{conn: conn}, do: %{conn: log_in_user(conn, insert(:user, role: :admin))}

    defp save!(view, target) do
      view |> form("#settings-form", %{"target" => target}) |> render_submit()
    end

    test "a disk that is not mounted is said, and the folder can be used as it is", ctx do
      back_up!(ctx.deployment)
      unmount!(ctx.root)

      {:ok, view, _html} = live(ctx.conn, ~p"/settings?section=backups")
      assert has_element?(view, "#backup-target-status.hl-ink-error", "may not be mounted")

      view |> element("#use-backup-folder") |> render_click()

      assert has_element?(view, "#backup-target-status.hl-ink-success", "Local disk")
      refute has_element?(view, "#use-backup-folder")
      assert %{status: :completed} = back_up!(ctx.deployment)
    end

    test "choosing a folder marks it", ctx do
      new = ctx.root <> "-new"
      {:ok, view, _html} = live(ctx.conn, ~p"/settings?section=backups")
      save!(view, %{"root" => new})

      assert LocalDisk.marked?(%{root: new})
      assert has_element?(view, "#flash-info", "Backups will be written to Local disk.")
    end

    test "saving something else about it does not", ctx do
      unmount!(ctx.root)
      {:ok, view, _html} = live(ctx.conn, ~p"/settings?section=backups")
      save!(view, %{"compression" => "gzip"})

      assert File.ls!(ctx.root) == []
      assert has_element?(view, "#flash-error", "may not be mounted")
      assert TargetConfig.compression() == :gzip
    end
  end
end
