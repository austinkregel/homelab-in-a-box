defmodule Homelab.Backups.InventoryTest do
  @moduledoc """
  What HIAB has recorded about its backups against what is at the destination: archives it
  has no record of, records whose archive is gone, and a destination that does not answer.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Coverage, Instance, Inventory, Keys, Mount, Retention}
  alias Homelab.Backups.Instance.Backup
  alias Homelab.Backups.{StoredManifest, TargetConfig}
  alias Homelab.Backups.Targets.{LocalDisk, S3}
  alias Homelab.BackupTarget
  alias Homelab.Deployments
  alias Homelab.DumpDaemon
  alias Homelab.FakeS3
  alias Homelab.Services.ActivityLog
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    target = BackupTarget.configure_local()
    BackupTarget.confirm_recovery_key()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
    space = insert(:tenant, name: "Orchard")
    app = deploy(space, "Notes")

    Map.merge(target, %{
      app: app,
      space: space,
      config: %{root: target.backup_root},
      data: BackupTarget.seed_service!(app.app_template.slug, %{"a.txt" => "first"})
    })
  end

  defp deploy(space, name) do
    slug = "#{String.downcase(name)}-#{System.unique_integer([:positive])}"
    template = insert(:app_template, name: name, slug: slug)
    insert(:deployment, tenant: space, app_template: template)
  end

  defp back_up!(app, attrs \\ []) do
    job = insert(:backup_job, [deployment: app, status: :pending] ++ attrs)
    {:ok, %{status: :completed}} = Backups.execute_backup(job)
    Repo.get!(BackupJob, job.id)
  end

  # As in a database that was restored from a backup of HIAB from before this one was made.
  defp forget_row!(%BackupJob{id: id}), do: Repo.delete!(Repo.get(BackupJob, id))

  defp states do
    {:ok, archives} = Inventory.look()
    Map.new(archives, &{&1.key, &1.state})
  end

  defp manifest_file(root, archive_key),
    do: Path.join([root, StoredManifest.key(archive_key), "frames", "00000000"])

  defp stored_manifest(%{config: config}, archive_key) do
    {:ok, key} = Keys.read()
    {:ok, objects} = LocalDisk.list(config, "")
    archive = objects |> StoredManifest.archives() |> Enum.find(&(&1.key == archive_key))
    StoredManifest.read(LocalDisk, config, archive, key)
  end

  # Stores it again, signed, with what `change` makes of it.
  defp change_manifest!(ctx, manifest, change) do
    {:ok, key} = Keys.read()
    {:ok, _} = File.rm_rf(Path.join(ctx.backup_root, StoredManifest.key(manifest["key"])))
    :ok = StoredManifest.write(LocalDisk, ctx.config, change.(manifest), key)
  end

  defp take_away!(root, key) do
    File.rename!(Path.join(root, key), Path.join(Path.dirname(root), "elsewhere"))
    fn -> File.rename!(Path.join(Path.dirname(root), "elsewhere"), Path.join(root, key)) end
  end

  describe "an archive with a manifest and no record" do
    test "is recorded under its app, and can be restored", ctx do
      job = back_up!(ctx.app, trigger: :scheduled)
      forget_row!(job)
      File.write!(Path.join(ctx.data, "a.txt"), "second")
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic())

      assert states() == %{job.archive_key => :recorded}
      assert_received :archives_checked

      assert [found] = Repo.all(BackupJob)
      assert found.deployment_id == ctx.app.id
      assert found.status == :completed
      assert found.trigger == :scheduled
      assert found.archive_state == :present
      assert found.completed_at == StoredManifest.made_at(job.manifest)
      assert found.manifest == job.manifest

      assert {:ok, _} = Backups.request_restore(found.id)
      [restore] = Backups.list_pending_restores()
      {:ok, running} = Backups.start_restore(restore)
      assert {:ok, %{status: :completed}} = Backups.run_restore(running)
      assert File.read!(Path.join(ctx.data, "a.txt")) == "first"
    end

    test "is recorded once", ctx do
      job = back_up!(ctx.app)
      forget_row!(job)

      for _ <- 1..2, do: assert(states() == %{job.archive_key => :recorded})
      assert Repo.aggregate(BackupJob, :count) == 1
    end

    test "counts as a backup of the app", ctx do
      job = back_up!(ctx.app)
      forget_row!(job)
      assert Backups.coverage() |> Enum.map(& &1.state) == [:unprotected]

      states()
      assert Backups.coverage() |> Enum.map(& &1.state) == [:protected]
    end

    test "is never deleted by retention", ctx do
      jobs = for _ <- 1..3, do: back_up!(ctx.app, trigger: :scheduled)
      Enum.each(jobs, &forget_row!/1)
      {:ok, _} = Backups.put_schedule(ctx.app.id, %{enabled: true, time_of_day: ~T[03:00:00]})
      {:ok, _} = Settings.set(Retention.settings_keys().daily, "1")
      {:ok, _} = Settings.set(Retention.settings_keys().weekly, "0")

      states()

      assert Retention.prune(ctx.app.id) == []
      assert map_size(states()) == 3
      assert Enum.all?(Repo.all(BackupJob), &(&1.prune_blocked =~ "found it at the destination"))
    end

    test "goes to the right one of two apps with the same name in the same space", ctx do
      twin =
        insert(:deployment,
          tenant: insert(:tenant, name: "Orchard"),
          app_template: ctx.app.app_template
        )

      twin = twin |> Ecto.Changeset.change(inserted_at: ~N[2026-01-02 03:04:05]) |> Repo.update!()

      job = back_up!(ctx.app)
      forget_row!(job)
      states()

      assert [%{deployment_id: id}] = Repo.all(BackupJob)
      assert id == ctx.app.id
      refute id == twin.id
    end

    # A database restored from an older backup gives the numbers after it out again.
    test "is not another app's that has its number now", ctx do
      job = back_up!(ctx.app)
      forget_row!(job)

      ctx.app |> Ecto.Changeset.change(inserted_at: ~N[2026-01-02 03:04:05]) |> Repo.update!()

      assert {:ok, [archive]} = Inventory.look()
      assert %{state: :unmatched, names: %{app: "Notes", space: "Orchard"}} = archive
      assert Repo.all(BackupJob) == []
    end

    test "is of no app once its app is deleted", ctx do
      job = back_up!(ctx.app)
      {:ok, _} = Deployments.delete_deployment(ctx.app)
      assert states() == %{job.archive_key => :unmatched}
      assert Repo.all(BackupJob) == []
    end

    test "is left alone when another recovery key opens it", ctx do
      job = back_up!(ctx.app)
      forget_row!(job)
      File.rm!(Keys.key_path())
      Keys.ensure!()

      assert states() == %{job.archive_key => :other_key}
      assert Repo.all(BackupJob) == []
    end

    test "is left alone when the manifest is damaged, and the others are recorded", ctx do
      [damaged, whole] = for _ <- 1..2, do: back_up!(ctx.app)
      Enum.each([damaged, whole], &forget_row!/1)
      File.write!(manifest_file(ctx.backup_root, damaged.archive_key), "{")

      assert states() == %{damaged.archive_key => :unreadable, whole.archive_key => :recorded}
      assert [%{archive_key: key}] = Repo.all(BackupJob)
      assert key == whole.archive_key
    end

    test "is left alone when an app is named that makes no sense", ctx do
      job = back_up!(ctx.app)
      forget_row!(job)

      for app <- [nil, "Notes", %{}, %{"id" => %{}, "created_at" => []}] do
        change_manifest!(ctx, job.manifest, &Map.put(&1, "app", app))
        assert {:ok, [%{state: :unmatched, names: nil}]} = Inventory.look()
      end
    end

    test "is not recorded again after its record is deleted", ctx do
      job = back_up!(ctx.app)
      {:ok, _} = Backups.delete_backup_job(job)

      assert states() == %{job.archive_key => :forgotten}
      assert Repo.all(BackupJob) == []
    end

    test "is not recorded while the run that writes it goes on", ctx do
      job = back_up!(ctx.app)
      forget_row!(job)
      running = insert(:backup_job, deployment: ctx.app, status: :running)

      :ok =
        Backups.Unfinished.note(running, LocalDisk, ctx.config, [
          StoredManifest.key(job.archive_key),
          job.archive_key
        ])

      assert states() == %{job.archive_key => :recorded}
      assert [%{status: :running}] = Repo.all(BackupJob)
    end
  end

  describe "the manifest of a backup from before they were stored" do
    setup ctx do
      job = back_up!(ctx.app)
      old = Map.drop(job.manifest, ~w(app created_at hiab_version trigger))
      job = job |> Ecto.Changeset.change(manifest: old) |> Repo.update!()
      File.rm_rf!(Path.join(ctx.backup_root, StoredManifest.key(job.archive_key)))
      %{job: job}
    end

    test "is stored, with the app it is of and when it was made", ctx do
      states()

      assert {:ok, manifest} = stored_manifest(ctx, ctx.job.archive_key)
      assert manifest["app"]["id"] == ctx.app.id
      assert manifest["app"]["space"] == "Orchard"
      assert StoredManifest.made_at(manifest) == ctx.job.completed_at
      assert manifest["wrapped_data_key"] == ctx.job.manifest["wrapped_data_key"]

      # Which is all another HIAB needs.
      forget_row!(ctx.job)
      states()
      assert [%{archive_key: key, deployment_id: id}] = Repo.all(BackupJob)
      assert {key, id} == {ctx.job.archive_key, ctx.app.id}
    end

    test "is stored once", ctx do
      states()
      file = manifest_file(ctx.backup_root, ctx.job.archive_key)
      File.touch!(file, ~N[2026-01-02 03:04:05] |> NaiveDateTime.to_erl())
      before = File.stat!(file)

      states()
      assert File.stat!(file) == before
    end

    test "is not stored under a key that does not open it", ctx do
      File.rm!(Keys.key_path())
      Keys.ensure!()
      states()
      refute File.exists?(manifest_file(ctx.backup_root, ctx.job.archive_key))
    end

    test "is stored once its destination is the one in use again", ctx do
      root = TargetConfig.settings_keys().root
      {:ok, _} = Settings.set(root, ctx.backup_root <> "-other")
      states()
      assert Repo.get(BackupJob, ctx.job.id).archive_state == :missing
      refute File.exists?(manifest_file(ctx.backup_root, ctx.job.archive_key))

      {:ok, _} = Settings.set(root, ctx.backup_root)
      states()
      assert Repo.get(BackupJob, ctx.job.id).archive_state == :present
      assert File.exists?(manifest_file(ctx.backup_root, ctx.job.archive_key))
    end

    test "says so when it cannot be stored", ctx do
      s3 = FakeS3.start!()
      FakeS3.configure!(s3)
      ctx.job |> Ecto.Changeset.change(target_kind: "s3") |> Repo.update!()
      bytes = File.read!(Path.join([ctx.backup_root, ctx.job.archive_key, "frames", "00000000"]))
      Agent.update(s3.store, &put_in(&1.objects["hiab/#{ctx.job.archive_key}"], bytes))
      FakeS3.refuse(s3, fn method, _key -> method == "POST" end)
      Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

      assert states() == %{ctx.job.archive_key => :recorded}
      assert_receive {:activity_event, %{level: :error, message: "Some backups cannot be" <> _}}
      assert FakeS3.keys(s3) == ["hiab/#{ctx.job.archive_key}"]
    end
  end

  # Each with what its objects' keys start with, which is not to change: they are stored.
  for {prefix, stored} <- [
        {"", ""},
        {"/hiab/", "hiab/"},
        {"homelab//hiab", "homelab/hiab/"},
        {"a&b", "a&b/"},
        {"x<y>\"z\"'s", "x<y>\"z\"'s/"},
        {"a&amp;b", "a&amp;b/"},
        {"my backups/ü", "my backups/ü/"}
      ] do
    test "a backup in a bucket under the prefix #{inspect(prefix)} is found", ctx do
      s3 = FakeS3.start!(prefix: unquote(prefix), page: 1)
      FakeS3.configure!(s3)
      job = back_up!(ctx.app)
      manifest = StoredManifest.key(job.archive_key)
      assert FakeS3.keys(s3) == Enum.map([job.archive_key, manifest], &(unquote(stored) <> &1))

      assert states() == %{job.archive_key => :recorded}
      assert Repo.get(BackupJob, job.id).archive_state == :present
      assert Backups.check_restorable(Repo.get(BackupJob, job.id)) == :ok

      {:ok, _cut_off} = S3.open(s3, "notes/1")
      assert FakeS3.uploads(s3) == [unquote(stored) <> "notes/1"]
      assert S3.discard(s3, "notes/1") == :ok
      assert FakeS3.uploads(s3) == []
    end
  end

  describe "a backup whose archive is not at the destination" do
    test "is not offered as a restore, and does not protect the app", ctx do
      job = back_up!(ctx.app)
      put_back = take_away!(ctx.backup_root, job.archive_key)
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic(ctx.app.id))
      states()
      id = ctx.app.id
      assert_received {:backup_job_changed, ^id}

      job = Repo.get(BackupJob, job.id)
      assert job.archive_state == :missing
      assert Backups.request_restore(job.id) == {:error, :archive_missing}
      refute Coverage.restorable?(job)
      assert [%{state: :unprotected}] = Backups.coverage()

      put_back.()
      states()
      assert [%{state: :protected}] = Backups.coverage()
      assert {:ok, _} = Backups.request_restore(job.id)
    end

    test "is not known to be there or gone while the destination does not answer", ctx do
      job = back_up!(ctx.app)
      File.rename!(ctx.backup_root, ctx.backup_root <> ".disk")
      File.mkdir!(ctx.backup_root)

      assert {:error, {:backup_disk_missing, _}} = Inventory.look()
      job = Repo.get(BackupJob, job.id)
      assert job.archive_state == :unchecked
      assert [%{state: :unchecked}] = Backups.coverage()

      # Nothing was found, so one that failed to be looked for is still offered.
      assert {:ok, _} = Backups.request_restore(job.id)
    end

    test "takes one mount's protection and leaves another's", ctx do
      [first, second] = for _ <- 1..2, do: back_up!(ctx.app)
      take_away!(ctx.backup_root, second.archive_key)
      states()

      assert Repo.get(BackupJob, first.id).archive_state == :present
      assert [%{state: :protected}] = Backups.coverage()
      assert Repo.aggregate(Mount, :count) == 1
    end
  end

  describe "HIAB's own backup" do
    setup ctx do
      DumpDaemon.use!("a dump")
      :ok = Keys.mark_escrowed()
      on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
      {:ok, backup} = Instance.request_backup()
      {:ok, running} = Instance.start_run(backup)
      {:ok, %{status: :completed} = backup} = Instance.run(running)
      %{backup: backup, root: ctx.backup_root}
    end

    defp protection, do: Instance.protection(DateTime.utc_now())

    test "protects while it is at the destination", ctx do
      assert protection() == :protected
      put_back = take_away!(ctx.root, ctx.backup.archive_key)
      Phoenix.PubSub.subscribe(Homelab.PubSub, Instance.topic())

      states()
      assert_received :instance_backup_changed
      assert protection() == {:unprotected, :archive_missing}

      put_back.()
      assert states() == %{ctx.backup.archive_key => :instance}
      assert protection() == :protected
    end

    test "is not known to protect while the disk is away", ctx do
      File.rename!(ctx.root, ctx.root <> ".disk")
      File.mkdir!(ctx.root)
      Inventory.look()
      assert protection() == {:unprotected, :unchecked}

      File.rm_rf!(ctx.root)
      File.rename!(ctx.root <> ".disk", ctx.root)
      Inventory.look()
      assert protection() == :protected
    end

    # As a run leaves it that has not ended, of this HIAB or another.
    test "is not listed without a manifest and a record", ctx do
      File.rm_rf!(Path.join(ctx.root, StoredManifest.key(ctx.backup.archive_key)))
      Repo.delete_all(Backup)
      assert states() == %{}
    end
  end

  describe "what was known when the destination stops answering" do
    defp away!(root) do
      File.rename!(root, root <> ".disk")
      File.mkdir!(root)
      assert {:error, {:backup_disk_missing, _}} = Inventory.look()
      :ok
    end

    defp back!(root) do
      File.rm_rf!(root)
      File.rename!(root <> ".disk", root)
      :ok
    end

    defp cut!(root, key),
      do: File.write!(Path.join([root, key, "frames", "00000000"]), "cut")

    defp state(%{id: id, __struct__: schema}), do: Repo.get(schema, id).archive_state

    test "keeps the good backups that retention kept for the damaged ones", ctx do
      counts = Retention.settings_keys()
      {:ok, _} = Settings.set(counts.daily, "3")
      {:ok, _} = Settings.set(counts.weekly, "0")
      on_exit(fn -> for key <- Map.values(counts), do: Settings.evict(key) end)

      jobs =
        for days <- 6..1//-1 do
          at = DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.truncate(:second)

          back_up!(ctx.app, trigger: :scheduled)
          |> Ecto.Changeset.change(completed_at: at)
          |> Repo.update!()
        end

      {good, newest} = Enum.split(jobs, 3)

      {:ok, _} =
        Backups.put_schedule(ctx.app.id, %{enabled: true, time_of_day: ~T[03:00:00]})

      for job <- newest, do: cut!(ctx.backup_root, job.archive_key)
      states()
      assert Retention.prune(ctx.app.id) == []

      away!(ctx.backup_root)
      back!(ctx.backup_root)

      assert Retention.prune(ctx.app.id) == []
      states()
      assert Enum.map(good, &state/1) == [:present, :present, :present]
    end

    test "leaves a damaged backup damaged, and one that was there unchecked", ctx do
      [there, damaged] = for _ <- 1..2, do: back_up!(ctx.app)
      cut!(ctx.backup_root, damaged.archive_key)
      states()

      away!(ctx.backup_root)
      assert {state(there), state(damaged)} == {:unchecked, :damaged}
      assert [%{state: :unchecked, last_completed_at: at}] = Backups.coverage()
      assert at == there.completed_at
      assert Backups.request_restore(damaged.id) == {:error, :archive_damaged}

      back!(ctx.backup_root)
      states()
      assert {state(there), state(damaged)} == {:present, :damaged}
    end

    test "leaves one that was gone gone, until a look finds it", ctx do
      job = back_up!(ctx.app)
      put_back = take_away!(ctx.backup_root, job.archive_key)
      states()

      away!(ctx.backup_root)
      assert state(job) == :missing
      assert [%{state: :unprotected}] = Backups.coverage()

      back!(ctx.backup_root)
      put_back.()
      states()
      assert state(job) == :present
      assert [%{state: :protected}] = Backups.coverage()
    end

    test "follows the key in use", ctx do
      [job, damaged] = for _ <- 1..2, do: back_up!(ctx.app)
      cut!(ctx.backup_root, damaged.archive_key)
      states()
      kept = File.read!(Keys.key_path())
      File.rm!(Keys.key_path())
      Keys.ensure!()

      away!(ctx.backup_root)
      assert {state(job), state(damaged)} == {:other_key, :damaged}

      File.write!(Keys.key_path(), kept)
      assert {:error, _} = Inventory.look()
      assert {state(job), state(damaged)} == {:unchecked, :damaged}
    end

    for {what, state, reason} <- [
          {"gone", :missing, :archive_missing},
          {"damaged", :damaged, :archive_damaged}
        ] do
      test "leaves HIAB's own #{what}, until a look finds it whole", ctx do
        DumpDaemon.use!("a dump")
        {:ok, backup} = Instance.request_backup()
        {:ok, running} = Instance.start_run(backup)
        {:ok, %{status: :completed} = backup} = Instance.run(running)
        put_back = take_away!(ctx.backup_root, backup.archive_key)

        if unquote(state) == :damaged do
          File.mkdir_p!(Path.join([ctx.backup_root, backup.archive_key, "frames"]))
          cut!(ctx.backup_root, backup.archive_key)
        end

        states()
        away!(ctx.backup_root)
        assert state(backup) == unquote(state)
        assert Instance.protection(DateTime.utc_now()) == {:unprotected, unquote(reason)}

        back!(ctx.backup_root)
        File.rm_rf!(Path.join(ctx.backup_root, backup.archive_key))
        put_back.()
        states()
        assert Instance.protection(DateTime.utc_now()) == :protected
      end
    end
  end

  test "without a destination, nothing is known of the archives", ctx do
    job = back_up!(ctx.app)
    BackupTarget.unconfigure()
    assert Inventory.look() == {:error, :no_target_configured}
    assert Repo.get(BackupJob, job.id).archive_state == :unchecked
  end
end
