defmodule Homelab.Backups.ProtectionTest do
  @moduledoc """
  An app, and HIAB itself, are protected only while a backup of them could be restored:
  with all of its archive at the destination, what opens it beside it, and the recovery key
  it was made under in use.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Instance, Inventory, Keys, StoredManifest}
  alias Homelab.Backups.Instance.Backup
  alias Homelab.Backups.Targets.{LocalDisk, S3}
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.FakeS3
  alias Homelab.Services.ActivityLog
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    target = BackupTarget.configure_local()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
    space = insert(:tenant, name: "Orchard")
    app = insert(:deployment, tenant: space, app_template: insert(:app_template, slug: "notes"))
    BackupTarget.seed_service!("notes", %{"a.txt" => "data"})

    Map.merge(target, %{app: app, config: %{root: target.backup_root}})
  end

  defp back_up!(app) do
    job = insert(:backup_job, deployment: app, status: :pending)
    {:ok, %{status: :completed} = job} = Backups.execute_backup(job)
    Repo.get!(BackupJob, job.id)
  end

  defp back_up_hiab! do
    DumpDaemon.use!("a dump of a database")
    :ok = Keys.mark_escrowed()
    on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
    {:ok, backup} = Instance.request_backup()
    {:ok, running} = Instance.start_run(backup)
    {:ok, %{status: :completed} = backup} = Instance.run(running)
    backup
  end

  defp file(root, key), do: Path.join([root, key, "frames", "00000000"])
  defp manifest_file(root, key), do: file(root, StoredManifest.key(key))

  # The key in use is confirmed only here: from then on, a look that finds an app's first
  # backup also has HIAB back itself up.
  defp coverage do
    BackupTarget.confirm_recovery_key()
    [%{state: state}] = Backups.coverage()
    state
  end

  defp protection, do: Instance.protection(DateTime.utc_now())

  defp look! do
    {:ok, archives} = Inventory.look()
    archives
  end

  # As the restore command would find it on another machine.
  defp readable?(target \\ LocalDisk, config, key) do
    {:ok, recovery_key} = Keys.read()
    {:ok, objects} = target.list(config, "")
    archive = objects |> StoredManifest.archives() |> Enum.find(&(&1.key == key))
    match?({:ok, _}, StoredManifest.read(target, config, archive, recovery_key))
  end

  defp another_key! do
    File.rm!(Keys.key_path())
    Keys.ensure!()
  end

  describe "an archive that was cut" do
    test "to nothing, or by a byte, protects no app and is not restored", ctx do
      job = back_up!(ctx.app)
      whole = File.read!(file(ctx.backup_root, job.archive_key))
      look!()
      assert coverage() == :protected

      for kept <- [0, byte_size(whole) - 1] do
        File.write!(file(ctx.backup_root, job.archive_key), binary_part(whole, 0, kept))
        look!()
        assert coverage() == :unprotected
        assert Repo.get(BackupJob, job.id).archive_state == :damaged
        assert Backups.request_restore(job.id) == {:error, :archive_damaged}
        assert Backups.last_restorable_at([Repo.get(BackupJob, job.id)]) == nil
      end

      File.write!(file(ctx.backup_root, job.archive_key), whole)
      look!()
      assert coverage() == :protected
    end

    test "does not protect HIAB", ctx do
      %{archive_key: key} = back_up_hiab!()
      whole = File.read!(file(ctx.backup_root, key))

      File.write!(file(ctx.backup_root, key), "")
      look!()
      assert protection() == {:unprotected, :archive_damaged}

      File.write!(file(ctx.backup_root, key), whole)
      look!()
      assert protection() == :protected
    end

    test "is recorded as damaged when HIAB finds it with no record", ctx do
      job = back_up!(ctx.app)
      Repo.delete!(job)
      File.write!(file(ctx.backup_root, job.archive_key), "")

      assert [%{state: :recorded}] = look!()
      assert [%{archive_state: :damaged}] = Repo.all(BackupJob)
    end
  end

  describe "a manifest that is gone or damaged" do
    for {what, damage} <- [
          {"gone", quote(do: &File.rm_rf!(Path.dirname(Path.dirname(&1))))},
          {"empty", quote(do: &File.write!(&1, ""))},
          {"replaced", quote(do: &File.write!(&1, "{}"))},
          # Of the size it was.
          {"changed in place",
           quote(do: fn file -> File.write!(file, String.reverse(File.read!(file))) end)}
        ] do
      test "is written again for an app's newest: #{what}", ctx do
        job = back_up!(ctx.app)
        unquote(damage).(manifest_file(ctx.backup_root, job.archive_key))
        refute readable?(ctx.config, job.archive_key)

        look!()
        assert readable?(ctx.config, job.archive_key)
        assert coverage() == :protected
      end

      test "is written again for HIAB's newest: #{what}", ctx do
        %{archive_key: key} = back_up_hiab!()
        unquote(damage).(manifest_file(ctx.backup_root, key))
        refute readable?(ctx.config, key)

        assert [%{state: :instance}] = look!()
        assert readable?(ctx.config, key)
        assert protection() == :protected
      end
    end

    # What only its size tells, for one that is not the newest.
    test "is written again for an older one that has another size", ctx do
      [older, _newest] = for _ <- 1..2, do: back_up!(ctx.app)
      File.write!(manifest_file(ctx.backup_root, older.archive_key), "{}")

      look!()
      assert readable?(ctx.config, older.archive_key)
    end

    test "is left as it is when nothing is wrong with it", ctx do
      jobs = [back_up!(ctx.app), back_up!(ctx.app), back_up_hiab!()]
      files = for %{archive_key: key} <- jobs, do: manifest_file(ctx.backup_root, key)
      for file <- files, do: File.touch!(file, {{2026, 1, 2}, {3, 4, 5}})
      before = Enum.map(files, &File.stat!/1)

      for _ <- 1..2, do: look!()
      assert Enum.map(files, &File.stat!/1) == before
    end

    test "protects neither the app nor HIAB while it cannot be written", ctx do
      s3 = FakeS3.start!()
      FakeS3.configure!(s3)
      job = back_up!(ctx.app)
      own = back_up_hiab!()
      look!()
      assert {coverage(), protection()} == {:protected, :protected}

      for %{archive_key: key} <- [job, own],
          do: :ok = S3.delete(s3, StoredManifest.key(key))

      FakeS3.refuse(s3, fn method, _key -> method == "POST" end)
      assert length(look!()) == 2
      assert {coverage(), protection()} == {:unprotected, {:unprotected, :manifest_missing}}

      # This HIAB has what opens it, and can restore it.
      assert {:ok, _} = Backups.request_restore(job.id)

      assert Enum.any?(
               ActivityLog.recent(),
               &(&1.message =~ "could not be stored beside them" and &1.metadata[:backups] == 2)
             )

      FakeS3.refuse(s3, fn _method, _key -> false end)
      look!()
      assert {coverage(), protection()} == {:protected, :protected}
      for %{archive_key: key} <- [job, own], do: assert(readable?(S3, s3, key))
    end

    test "that could not be read is not taken for a damaged one", ctx do
      s3 = FakeS3.start!()
      FakeS3.configure!(s3)
      back_up!(ctx.app)
      test = self()

      FakeS3.refuse(s3, fn method, key ->
        if method == "POST", do: send(test, :written)
        method == "GET" and String.ends_with?(key, ".manifest")
      end)

      look!()
      assert coverage() == :unchecked
      refute_received :written
    end
  end

  describe "a backup from under another recovery key" do
    test "does not protect its app, and does again when its key is back", ctx do
      job = back_up!(ctx.app)
      kept = File.read!(Keys.key_path())
      another_key!()

      look!()
      assert coverage() == :unprotected
      assert Repo.get(BackupJob, job.id).archive_state == :other_key
      assert Backups.request_restore(job.id) == {:error, :key_mismatch}

      File.write!(Keys.key_path(), kept)
      look!()
      assert coverage() == :protected
    end

    test "leaves an app protected that has one under the key in use", ctx do
      back_up!(ctx.app)
      another_key!()
      back_up!(ctx.app)
      look!()
      assert coverage() == :protected
    end

    test "is known as that while the destination does not answer", ctx do
      back_up!(ctx.app)
      another_key!()
      BackupTarget.unconfigure()

      assert {:error, _} = Inventory.look()
      assert coverage() == :unprotected
    end

    test "of HIAB does not protect it", ctx do
      back_up_hiab!()
      another_key!()
      :ok = Keys.mark_escrowed()
      look!()
      assert protection() == {:unprotected, :under_another_key}
      assert ctx.config
    end

    test "has its manifest left alone", ctx do
      job = back_up!(ctx.app)
      File.write!(manifest_file(ctx.backup_root, job.archive_key), "{}")
      another_key!()
      look!()
      assert File.read!(manifest_file(ctx.backup_root, job.archive_key)) == "{}"
      assert Repo.aggregate(Backup, :count) == 0
    end
  end
end
