defmodule Homelab.Backups.InstanceRestoreTest do
  @moduledoc """
  What a restore of HIAB itself refuses before it needs a server to restore into, and the
  conversation it is asked for in. `Homelab.Backups.InstanceRestoreDaemonTest` restores.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureIO
  import Homelab.Factory

  alias Homelab.Backups.Failure
  alias Homelab.Backups.Instance
  alias Homelab.Backups.Instance.{Database, Restore}
  alias Homelab.Backups.Keys
  alias Homelab.Backups.Targets.{LocalDisk, S3}
  alias Homelab.BackupTarget
  alias Homelab.DumpDaemon
  alias Homelab.FakeS3
  alias Homelab.Release
  alias Homelab.Settings

  @moduletag :capture_log

  setup do
    target = BackupTarget.configure_local(daemon: false)
    DumpDaemon.use!("a dump")
    :ok = Keys.mark_escrowed()

    on_exit(fn ->
      for key <- ~w(backup_recovery_key_escrowed setup_completed), do: Settings.evict(key)
    end)

    {:ok, key} = Keys.read()
    Map.merge(target, %{config: %{root: target.backup_root}, key: key})
  end

  defp back_up! do
    {:ok, backup} = Instance.request_backup()
    {:ok, running} = Instance.start_run(backup)
    {:ok, %{status: :completed} = ended} = Instance.run(running)
    ended
  end

  defp put_env(name, value) do
    previous = System.get_env(name)
    if value, do: System.put_env(name, value), else: System.delete_env(name)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  # An empty database is still refused here, for the rest of the test's own connections.
  describe "an empty database" do
    test "is one that was migrated and has no records, while nobody uses it" do
      assert {:error, {:database_in_use, count}} = Restore.check()
      assert count > 0
    end

    test "is not one with something of somebody else's, in any schema" do
      for {sql, name} <- [
            {"CREATE TABLE recipes (id serial PRIMARY KEY)", "public.recipes"},
            {"CREATE VIEW public.apps AS SELECT 1 AS id", "public.apps"},
            {"CREATE SCHEMA shop", nil},
            {"CREATE TABLE shop.orders (id serial PRIMARY KEY)", "shop.orders"},
            # The name of one of HIAB's own, elsewhere.
            {"CREATE TABLE shop.tenants (id int)", "shop.tenants"},
            {"CREATE MATERIALIZED VIEW shop.sums AS SELECT 1 AS id", "shop.sums"},
            {"CREATE SEQUENCE shop.numbers", "shop.numbers"},
            {"CREATE TYPE shop.mood AS ENUM ('good')", "shop.mood"},
            {"CREATE FUNCTION shop.one() RETURNS int LANGUAGE sql AS 'SELECT 1'", "shop.one()"}
          ] do
        {:error, {:restored, found}} =
          Repo.transaction(fn ->
            if String.contains?(sql, "shop."), do: Repo.query!("CREATE SCHEMA shop")
            Repo.query!(sql)
            Repo.rollback({:restored, Restore.check()})
          end)

        if name,
          do: assert(found == {:error, {:database_not_hiabs, [name]}}),
          else: assert({:error, {:database_in_use, _}} = found)
      end
    end

    # They have the names of HIAB's, and are not.
    test "is not one of another application that has users and migrations too" do
      for version <- ["bigint", "varchar"] do
        assert {:error, {:found, found}} =
                 Repo.transaction(fn ->
                   for table <- Database.tables(),
                       do: Repo.query!(~s(DROP TABLE "#{table}" CASCADE))

                   Repo.query!("CREATE TABLE users (id serial PRIMARY KEY, name text)")
                   Repo.query!("CREATE TABLE schema_migrations (version #{version} PRIMARY KEY)")
                   Repo.query!("INSERT INTO schema_migrations VALUES ('20190101000000')")
                   Repo.rollback({:found, Restore.check()})
                 end)

        assert found ==
                 {:error, {:database_not_hiabs, ["public.schema_migrations", "public.users"]}}
      end

      assert {:error, {:found, {:error, {:database_not_hiabs, ["public.users"]}}}} =
               Repo.transaction(fn ->
                 for table <- Database.tables() -- ["users"],
                     do: Repo.query!(~s(DROP TABLE "#{table}" CASCADE))

                 Repo.rollback({:found, Restore.check()})
               end)
    end

    test "says what it found, up to ten of them" do
      Repo.query!("CREATE SCHEMA shop")
      for n <- 10..21, do: Repo.query!("CREATE TABLE shop.t#{n} (id int)")

      assert {:error, {:database_not_hiabs, found} = reason} = Restore.check()
      assert length(found) == 12
      assert Failure.describe(reason).summary =~ "shop.t10, shop.t11, "
      assert Failure.describe(reason).summary =~ "shop.t19 and 2 more."
    end

    test "can be one that was last started before a table got its present name" do
      Repo.query!("CREATE TABLE deployment_secrets (id int)")
      assert {:error, {:database_in_use, _count}} = Restore.check()
    end

    test "is not one with a space, an app, a user or a finished setup" do
      insert(:deployment)
      insert(:user)
      Settings.mark_setup_completed()

      assert {:error, {:database_not_empty, found}} = Restore.check()
      assert Keyword.keys(found) == [:space, :app, :"app template", :user, :"finished setup"]
    end

    test "is one that has only what the seed makes, where HIAB is seeded" do
      insert(:tenant, name: "Development", slug: "development")
      Settings.mark_setup_completed()
      assert {:error, {:database_not_empty, _}} = Restore.check()

      put_env("HOMELAB_SEED_SETUP", "true")
      assert {:error, {:database_in_use, _}} = Restore.check()

      insert(:tenant, name: "Orchard", slug: "orchard")
      assert Restore.check() == {:error, {:database_not_empty, [space: 1]}}
    end
  end

  test "the secrets have to be on a volume, or the keys would go with the container" do
    Application.put_env(:homelab, :containerized, true)
    on_exit(fn -> Application.delete_env(:homelab, :containerized) end)
    put_env("HOMELAB_SECRETS_DIR", "/dev/shm/hiab-secrets")

    assert Restore.check() == {:error, {:secrets_not_kept, "/dev/shm/hiab-secrets"}}
  end

  describe "a backup" do
    setup ctx do
      {:ok, server} = Database.server()
      %{manifest: manifest} = back_up!()
      made = DumpDaemon.removed()

      prepare = fn manifest, key ->
        Restore.prepare(manifest, LocalDisk, ctx.config, key, server)
      end

      %{manifest: manifest, prepare: prepare, server: server, made: made}
    end

    test "is refused with another recovery key", ctx do
      other = :crypto.strong_rand_bytes(32)
      assert ctx.prepare.(ctx.manifest, other) == {:error, :key_mismatch}
    end

    test "is refused when a part of it is damaged, before a container is made", ctx do
      [frame | _] =
        Path.wildcard(Path.join([ctx.backup_root, ctx.manifest["key"], "frames", "*"]))

      <<head::binary-size(200), byte, rest::binary>> = File.read!(frame)
      File.write!(frame, <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>)

      assert {:error, {:frame_tampered, 0}} = ctx.prepare.(ctx.manifest, ctx.key)
      assert DumpDaemon.removed() == ctx.made
    end

    # A release can bring a migration dated before one that an earlier release had.
    test "is refused when it is from a newer HIAB, whatever the migration is dated", ctx do
      Repo.query!(
        "INSERT INTO schema_migrations (version, inserted_at) VALUES (20260101000001, now())"
      )

      %{manifest: newer} = back_up!()

      version = to_string(Application.spec(:homelab, :vsn))
      assert ctx.prepare.(newer, ctx.key) == {:error, {:backup_newer, version, version}}
    end

    test "is refused when SECRET_KEY_BASE is set to another key", ctx do
      put_env("SECRET_KEY_BASE", "another key")
      assert ctx.prepare.(ctx.manifest, ctx.key) == {:error, :secret_key_base_differs}
    end
  end

  # It holds a copy of the database, and its password.
  describe "the container a backup is made ready in is removed" do
    setup do
      {:ok, server} = Database.server()
      %{server: server}
    end

    test "when the storage stops giving the archive", ctx do
      s3 = FakeS3.start!()
      FakeS3.configure!(s3)
      %{manifest: manifest} = back_up!()
      made = DumpDaemon.removed()

      # The archive is read whole before there is a container, and once more into it.
      reads = :counters.new(1, [])

      FakeS3.refuse(s3, fn "GET", _archive ->
        :counters.add(reads, 1, 1)
        :counters.get(reads, 1) > 1
      end)

      assert {:error, {:read_failed, {:range_failed, 403, _}}} =
               Restore.prepare(manifest, S3, s3, ctx.key, ctx.server)

      assert DumpDaemon.removed() == made + 1
    end

    test "when anything raises", ctx do
      %{manifest: manifest} = back_up!()
      made = DumpDaemon.removed()
      DumpDaemon.put(during: fn -> raise "the database is gone" end)

      assert_raise RuntimeError, "the database is gone", fn ->
        Restore.prepare(manifest, LocalDisk, ctx.config, ctx.key, ctx.server)
      end

      assert DumpDaemon.removed() == made + 1
    end
  end

  describe "the command" do
    test "asks nothing of an install in use, and says what is in it" do
      insert(:deployment)
      output = capture_io(fn -> assert Release.Restore.converse() == :error end)

      assert output =~ "This HIAB is in use"
      assert output =~ "app: 1"
      refute output =~ "Recovery key"
    end
  end
end
