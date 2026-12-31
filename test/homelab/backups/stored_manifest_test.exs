defmodule Homelab.Backups.StoredManifestTest do
  @moduledoc """
  An archive's manifest beside it at the destination: what it says, when it is there, and
  what happens to one that is damaged.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Backups.{Archive, BackupJob, Failure, Keys, Retention, StoredManifest}
  alias Homelab.Backups.Targets.{LocalDisk, S3}
  alias Homelab.BackupTarget
  alias Homelab.Deployments.Environment
  alias Homelab.FakeS3
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    target = BackupTarget.configure_local()
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})

    deployment =
      insert(:deployment,
        tenant: insert(:tenant, name: "Orchard"),
        app_template: insert(:app_template, name: "Notes", slug: "notes")
      )

    BackupTarget.seed_service!("notes", %{"a.txt" => "data"})
    Map.merge(target, %{deployment: deployment, config: %{root: target.backup_root}})
  end

  defp back_up!(deployment, attrs \\ []) do
    job = insert(:backup_job, [deployment: deployment, status: :pending] ++ attrs)
    {:ok, ended} = Backups.execute_backup(job)
    ended
  end

  # As HIAB reads it, by what the listing says of it.
  defp stored(target, config, archive_key) do
    {:ok, recovery_key} = Keys.read()
    {:ok, objects} = target.list(config, "")
    archive = objects |> StoredManifest.archives() |> Enum.find(&(&1.key == archive_key))
    StoredManifest.read(target, config, archive, recovery_key)
  end

  describe "a backup of an app" do
    test "can be read with nothing but the destination and the recovery key", ctx do
      %{status: :completed, archive_key: key} = back_up!(ctx.deployment)
      {:ok, recovery_key} = Keys.read()
      Repo.delete_all(BackupJob)

      assert {:ok, manifest} = stored(LocalDisk, ctx.config, key)

      assert :ok =
               Archive.verify(manifest, LocalDisk, ctx.config,
                 master_key: Keys.backup_master_key(recovery_key)
               )

      assert [%{"path" => _, "source" => _}] = manifest["mounts"]
    end

    test "says which app and space it is of, and when and by what it was made", ctx do
      %{archive_key: key} = back_up!(ctx.deployment, trigger: :scheduled)
      {:ok, manifest} = stored(LocalDisk, ctx.config, key)

      assert manifest["app"] == %{
               "name" => "Notes",
               "slug" => "notes",
               "space" => "Orchard",
               "id" => ctx.deployment.id,
               "created_at" => NaiveDateTime.to_iso8601(ctx.deployment.inserted_at)
             }

      assert manifest["trigger"] == "scheduled"
      assert DateTime.diff(DateTime.utc_now(), StoredManifest.made_at(manifest)) < 60
      assert manifest["hiab_version"] == to_string(Application.spec(:homelab, :vsn))
      assert manifest["key_fingerprint"] == Keys.fingerprint_of(Keys.backup_master_key())
    end

    test "is the same as what the row has", ctx do
      job = back_up!(ctx.deployment)
      {:ok, stored} = stored(LocalDisk, ctx.config, job.archive_key)
      assert Repo.get(BackupJob, job.id).manifest == stored
    end

    test "says nothing of what is in the app's environment", ctx do
      :ok = Environment.put_platform(ctx.deployment.id, "DB_PASSWORD", "correct horse")
      %{archive_key: key} = back_up!(ctx.deployment)

      [file] =
        Path.wildcard(Path.join([ctx.backup_root, StoredManifest.key(key), "frames", "*"]))

      refute File.read!(file) =~ "horse"
      refute File.read!(file) =~ "DB_PASSWORD"
    end

    test "stores it last: without its manifest an archive is taken away again", ctx do
      s3 = FakeS3.start!()
      FakeS3.configure!(s3)

      FakeS3.refuse(s3, fn method, key ->
        method != "DELETE" and String.ends_with?(key, ".manifest")
      end)

      assert %{status: :failed, archive_key: nil} = back_up!(ctx.deployment)
      assert FakeS3.keys(s3) == []

      FakeS3.refuse(s3, fn method, key ->
        method == "PUT" and not String.ends_with?(key, ".manifest")
      end)

      assert %{status: :failed} = back_up!(ctx.deployment)
      assert FakeS3.keys(s3) == []
    end

    test "is in the storage class that was chosen, and its manifest is not", ctx do
      s3 = FakeS3.start!()
      FakeS3.configure!(Map.put(s3, :storage_class, "DEEP_ARCHIVE"))
      %{archive_key: key} = back_up!(ctx.deployment)

      assert FakeS3.classes(s3) == %{
               "hiab/#{key}" => "DEEP_ARCHIVE",
               "hiab/#{key}.manifest" => nil
             }

      assert {:ok, %{"key" => ^key}} = stored(S3, s3, key)
    end

    test "goes with its manifest when retention deletes it", ctx do
      {:ok, _} =
        Backups.put_schedule(ctx.deployment.id, %{enabled: true, time_of_day: ~T[03:00:00]})

      {:ok, _} = Settings.set(Retention.settings_keys().daily, "1")
      {:ok, _} = Settings.set(Retention.settings_keys().weekly, "0")

      old = back_up!(ctx.deployment)
      yesterday = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)
      old |> Ecto.Changeset.change(trigger: :scheduled, completed_at: yesterday) |> Repo.update!()

      new = back_up!(ctx.deployment)
      new |> Ecto.Changeset.change(trigger: :scheduled) |> Repo.update!()

      assert [{:deleted, _}] = Retention.prune(ctx.deployment.id)

      assert {:ok, objects} = LocalDisk.list(ctx.config, "")

      assert Enum.map(objects, & &1.key) == [
               new.archive_key,
               StoredManifest.key(new.archive_key)
             ]
    end

    test "is listed once", ctx do
      %{archive_key: key} = back_up!(ctx.deployment)
      assert {:ok, [%{key: ^key, state: :tracked}]} = Backups.repo_snapshots()
    end
  end

  describe "a damaged manifest" do
    setup ctx do
      %{archive_key: key} = back_up!(ctx.deployment)
      {:ok, manifest} = stored(LocalDisk, ctx.config, key)

      damage = fn bytes ->
        [file] =
          Path.wildcard(Path.join([ctx.backup_root, StoredManifest.key(key), "frames", "*"]))

        File.write!(file, bytes)
        stored(LocalDisk, ctx.config, key)
      end

      # With the signature that a HIAB which wrote this would have given it.
      {:ok, recovery_key} = Keys.read()

      sign = fn json ->
        signing_key = Keys.manifest_key(recovery_key)
        mac = :hmac |> :crypto.mac(:sha256, signing_key, json) |> Base.encode16(case: :lower)
        "HIAB manifest 1\n#{Keys.fingerprint_of(signing_key)}\n#{mac}\n#{json}"
      end

      %{manifest: manifest, damage: &damage.(sign.(&1)), damage_unsigned: damage}
    end

    test "is refused when it is not signed", %{manifest: manifest, damage_unsigned: damage} do
      for bytes <- ["", "not json", Jason.encode!(manifest), "HIAB manifest 1\n", <<0, 255, 1>>] do
        assert {:error, {:manifest_damaged, "it is not as HIAB wrote it"}} = damage.(bytes)
      end
    end

    test "is refused for whatever it lacks", %{manifest: manifest, damage: damage} do
      for field <- ~w(id key version compression frame_size frames plaintext_bytes stored_bytes
                      plaintext_sha256 archive_sha256 wrapped_data_key key_fingerprint created_at
                      hiab_version),
          broken <- [Map.delete(manifest, field), Map.put(manifest, field, %{})] do
        assert {:error, {:manifest_damaged, ^field} = reason} = damage.(Jason.encode!(broken))
        assert Failure.describe(reason).summary =~ field
      end
    end

    test "is refused when a value makes no sense", %{manifest: manifest, damage: damage} do
      for {field, value} <- [
            {"created_at", "yesterday"},
            {"created_at", "2026-13-45T99:00:00Z"},
            {"created_at", "2026-12-01T04:00:00+02:00"},
            {"frame_size", 0},
            {"plaintext_bytes", -1},
            {"key", "notes/another"}
          ] do
        broken = manifest |> Map.put(field, value) |> Jason.encode!()
        assert damage.(broken) == {:error, {:manifest_damaged, field}}
      end
    end

    test "is refused when it is not one", %{damage: damage} do
      for bytes <- ["", "not json", "[]", "null", <<0, 255, 1>>],
          do: assert({:error, {:manifest_damaged, "not JSON"}} = damage.(bytes))
    end

    test "is refused when a newer HIAB wrote it", %{manifest: manifest, damage: damage} do
      newer = manifest |> Map.put("version", 2) |> Jason.encode!()
      assert damage.(newer) == {:error, {:manifest_newer, 2}}
    end
  end
end
