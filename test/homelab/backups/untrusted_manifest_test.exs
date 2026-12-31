defmodule Homelab.Backups.UntrustedManifestTest do
  @moduledoc """
  What somebody who can write to the destination, and does not have the recovery key, can
  do with the manifests there: have none of theirs acted on.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{BackupJob, Instance, Inventory, Keys, Restore, StoredManifest}
  alias Homelab.Backups.Targets.{LocalDisk, S3}
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.FakeS3
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    target = BackupTarget.configure_local()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
    space = insert(:tenant, name: "Orchard")
    vault = deploy(space, "vault")
    notes = deploy(space, "notes")
    {:ok, key} = Keys.read()

    Map.merge(target, %{
      vault: vault,
      notes: notes,
      key: key,
      config: %{root: target.backup_root}
    })
  end

  defp deploy(space, slug) do
    app = insert(:deployment, tenant: space, app_template: insert(:app_template, slug: slug))
    BackupTarget.seed_service!(slug, %{"a.txt" => slug})
    app
  end

  defp back_up!(app) do
    job = insert(:backup_job, deployment: app, status: :pending)
    {:ok, %{status: :completed} = job} = Backups.execute_backup(job)
    job
  end

  defp file(root, key), do: Path.join([root, key, "frames", "00000000"])
  defp manifest_file(root, key), do: file(root, StoredManifest.key(key))

  # Copies an archive and its manifest to another key, and changes what the manifest says.
  # Whatever is before its JSON is left as it is.
  defp forge!(%{backup_root: root}, %BackupJob{archive_key: from}, to, change) do
    for copy <- [& &1, &StoredManifest.key/1] do
      File.mkdir_p!(Path.dirname(file(root, copy.(to))))
      File.cp!(file(root, copy.(from)), file(root, copy.(to)))
    end

    edit!(manifest_file(root, to), &(&1 |> Map.put("key", to) |> change.()))
  end

  defp edit!(file, change) do
    bytes = File.read!(file)
    {start, 1} = :binary.match(bytes, "{")
    <<before::binary-size(start), json::binary>> = bytes
    File.write!(file, before <> (json |> Jason.decode!() |> change.() |> Jason.encode!()))
  end

  defp states do
    {:ok, archives} = Inventory.look()
    Map.new(archives, &{&1.key, &1.state})
  end

  describe "a manifest that was changed" do
    test "does not put one app's archive under another", ctx do
      vault = back_up!(ctx.vault)
      notes = back_up!(ctx.notes)
      forged = "notes/20991231T000000Z-9-ffffffff"
      forge!(ctx, vault, forged, &Map.put(&1, "app", notes.manifest["app"]))

      assert states()[forged] == :unreadable
      assert Repo.aggregate(BackupJob, :count) == 2
    end

    test "does not get a mount's index recorded that is a script", ctx do
      job = back_up!(ctx.notes)
      forged = "notes/20991231T000000Z-9-ffffffff"
      shell = ~S(0"; touch /hiab-data/0/owned; ")

      forge!(ctx, job, forged, fn manifest ->
        update_in(manifest, ["mounts", Access.at(0)], &Map.put(&1, "index", shell))
      end)

      assert states()[forged] == :unreadable
      assert Repo.aggregate(BackupJob, :count) == 1
    end

    test "does not keep the other archives from being recorded", ctx do
      job = back_up!(ctx.notes)
      whole = back_up!(ctx.vault)
      Repo.delete!(whole)

      for {number, change} <- [
            {1, &Map.put(&1, "plaintext_bytes", 10 ** 30)},
            {2, &Map.put(&1, "id", "a\0b")}
          ] do
        forge!(ctx, job, "notes/2099123#{number}T000000Z-9-ffffffff", change)
      end

      assert states()[whole.archive_key] == :recorded
      assert Repo.get_by(BackupJob, archive_key: whole.archive_key)
    end

    test "is damaged too when it was only moved", ctx do
      job = back_up!(ctx.notes)
      forged = "notes/20991231T000000Z-9-ffffffff"

      for copy <- [& &1, &StoredManifest.key/1] do
        File.cp_r!(
          Path.join(ctx.backup_root, copy.(job.archive_key)),
          Path.join(ctx.backup_root, copy.(forged))
        )
      end

      assert states()[forged] == :unreadable
    end

    test "is not offered as a backup of HIAB either", ctx do
      DumpDaemon.use!("a dump")
      :ok = Keys.mark_escrowed()
      on_exit(fn -> Settings.evict("backup_recovery_key_escrowed") end)
      {:ok, backup} = Instance.request_backup()
      {:ok, running} = Instance.start_run(backup)
      {:ok, %{status: :completed, archive_key: key}} = Instance.run(running)

      assert {:ok, [%{"key" => ^key}]} = Instance.stored(LocalDisk, ctx.config, ctx.key)
      edit!(manifest_file(ctx.backup_root, key), &Map.put(&1, "frames", 2))

      assert {:ok, [{:unreadable, ^key, {:manifest_damaged, _}}]} =
               Instance.stored(LocalDisk, ctx.config, ctx.key)
    end
  end

  test "a manifest too large to be one is not read" do
    s3 = FakeS3.start!()
    FakeS3.configure!(s3)
    key = "notes/20991231T000000Z-9-ffffffff"

    Agent.update(s3.store, fn state ->
      objects = %{
        "hiab/#{key}" => "an archive",
        "hiab/#{key}.manifest" => String.duplicate(" ", 1024 * 1024 + 1)
      }

      %{state | objects: objects}
    end)

    test = self()

    FakeS3.refuse(s3, fn method, asked ->
      send(test, {:asked, method, asked})
      false
    end)

    assert states() == %{key => :unreadable}
    refute_received {:asked, "GET", "hiab/" <> _}
  end

  describe "a manifest that HIAB signed" do
    # So that what a restore acts on does not hang on the signature alone.
    test "is refused when it holds a value that cannot be acted on", ctx do
      %{manifest: manifest} = back_up!(ctx.notes)

      for change <- [
            &put_in(&1, ["mounts", Access.at(0), "index"], "0"),
            &put_in(&1, ["mounts", Access.at(0), "index"], -1),
            &put_in(&1, ["mounts", Access.at(0), "entries"], "all"),
            &put_in(&1, ["mounts", Access.at(0), "kind"], "socket"),
            &put_in(&1, ["mounts", Access.at(0), "path"], nil),
            &put_in(&1, ["mounts", Access.at(0), "source"], ["a"]),
            &update_in(&1, ["mounts"], fn [mount] -> [mount, mount] end),
            &Map.put(&1, "mounts", "all"),
            &Map.put(&1, "mounts", ["/data"]),
            &Map.put(&1, "stored_bytes", 2 ** 63),
            &Map.put(&1, "plaintext_bytes", 10 ** 30),
            &Map.put(&1, "app", %{"name" => "a\0b"}),
            &Map.put(&1, "app", %{"id" => 10 ** 30})
          ] do
        :ok = StoredManifest.write(LocalDisk, ctx.config, change.(manifest), ctx.key)
        [archive] = archives(LocalDisk, ctx.config)

        assert {:error, {:manifest_damaged, _}} =
                 StoredManifest.read(LocalDisk, ctx.config, archive, ctx.key)
      end
    end

    test "is read from S3 as from a folder", ctx do
      s3 = FakeS3.start!()
      FakeS3.configure!(s3)
      %{id: id} = back_up!(ctx.notes)
      [archive] = archives(S3, s3)
      assert {:ok, stored} = StoredManifest.read(S3, s3, archive, ctx.key)
      assert stored == Repo.get(BackupJob, id).manifest
    end

    test "is not written when it is too large to be read again", ctx do
      %{manifest: manifest} = back_up!(ctx.notes)
      large = Map.put(manifest, "skipped", String.duplicate("a", 1024 * 1024))

      assert {:error, {:manifest_too_large, bytes}} =
               StoredManifest.write(LocalDisk, ctx.config, large, ctx.key)

      assert bytes > 1024 * 1024
    end

    test "says it needs another key when it was signed under one", ctx do
      job = back_up!(ctx.notes)
      Repo.delete!(job)
      File.rm!(Keys.key_path())
      other = Keys.ensure!()
      [archive] = archives(LocalDisk, ctx.config)

      assert StoredManifest.read(LocalDisk, ctx.config, archive, other) ==
               {:error, :manifest_other_key}

      assert states() == %{job.archive_key => :other_key}

      # Which key it says it is under is not signed. It changes what is shown, and no more.
      edit!(manifest_file(ctx.backup_root, job.archive_key), &Map.put(&1, "id", "x"))
      assert states() == %{job.archive_key => :other_key}
      assert Repo.all(BackupJob) == []
    end
  end

  test "one that the database does not take is shown, and the others are recorded", ctx do
    [refused, whole] = for app <- [ctx.vault, ctx.notes], do: back_up!(app)
    for job <- [refused, whole], do: Repo.delete!(job)

    Repo.query!("""
    ALTER TABLE backup_jobs ADD CONSTRAINT not_the_vaults
      CHECK (archive_key NOT LIKE 'vault/%') NOT VALID
    """)

    assert states() == %{refused.archive_key => :not_recorded, whole.archive_key => :recorded}
  end

  test "a restore takes no index from a record that is not a number" do
    plan = %{
      parts: [
        %{path: "/data", kind: :dir, type: "volume", source: "notes", inside: []}
      ],
      skipped: []
    }

    mount = %{"path" => "/data", "kind" => "dir", "entries" => 1}

    assert {:ok, [%{"index" => 0}]} =
             Restore.match(%{"mounts" => [Map.put(mount, "index", 0)]}, plan)

    for index <- [~S(0"; reboot; "), -1, nil, 1.5],
        do:
          assert(
            Restore.match(%{"mounts" => [Map.put(mount, "index", index)]}, plan) ==
              {:error, {:manifest_damaged, "mounts"}}
          )
  end

  defp archives(target, config) do
    {:ok, objects} = target.list(config, "")
    StoredManifest.archives(objects)
  end
end
