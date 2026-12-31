defmodule Homelab.Backups.InstanceRestoreDaemonTest do
  @moduledoc """
  Restoring HIAB itself with real servers on a real daemon (`:integration`; see
  `Homelab.SwarmTestDaemon`): one server is the machine that was lost, another the new one.
  """
  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 300_000

  import ExUnit.CaptureIO
  import Homelab.Factory
  import Homelab.TestSecretKey, only: [with_key: 2]

  alias Homelab.Backups

  alias Homelab.Backups.{
    BackupJob,
    BackupSchedule,
    Hold,
    Instance,
    Keys,
    RestoreRun,
    Retention,
    TargetConfig
  }

  alias Homelab.Backups.Failure
  alias Homelab.Backups.Instance.{Backup, Database, PostgresTools, Restore}
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.BackupTarget
  alias Homelab.Crypto
  alias Homelab.Crypto.KeyCheck
  alias Homelab.DaemonPostgres
  alias Homelab.Deployments
  alias Homelab.Docker.Client
  alias Homelab.FakeS3
  alias Homelab.Release
  alias Homelab.Settings
  alias Homelab.SwarmTestDaemon
  alias Homelab.Tenants.Tenant

  setup do
    SwarmTestDaemon.use!(global: true)
    target = BackupTarget.configure_local(daemon: false)
    start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})

    on_exit(fn ->
      for key <-
            ~w(backup_recovery_key_escrowed reconciler_sweep_mode oidc_client_secret setup_completed),
          do: Settings.evict(key)
    end)

    Map.put(target, :config, %{root: target.backup_root})
  end

  # -- the machine that is lost --

  # A HIAB with two apps, one of them being deployed, caught with a backup going.
  defp fill! do
    keys = TargetConfig.settings_keys()

    # Written to this server too, which the settings of the test's own database are not on.
    for {key, value} <- [
          {keys.kind, Settings.get(keys.kind)},
          {keys.root, Settings.get(keys.root)},
          {"backup_recovery_key_escrowed", Keys.fingerprint()},
          {"reconciler_sweep_mode", "armed"},
          {"setup_completed", "true"}
        ],
        value,
        do: {:ok, _} = Settings.set(key, value)

    {:ok, _} = Settings.set("oidc_client_secret", "it's a secret", encrypt: true)

    space = insert(:tenant, name: "Orchard", slug: "orchard")

    photos =
      insert(:deployment, tenant: space, app_template: insert(:app_template, name: "Photos"))

    notes = insert(:deployment, tenant: space, app_template: insert(:app_template, name: "Notes"))
    insert(:user, email: "sam@example.com")

    {:ok, _} = Backups.put_schedule(photos.id, %{enabled: true, time_of_day: ~T[03:00:00]})

    kept =
      insert(:backup_job,
        deployment: photos,
        status: :completed,
        trigger: :scheduled,
        completed_at: ~U[2026-12-01 03:00:00Z]
      )

    going = insert(:backup_job, deployment: photos, status: :running)
    Repo.insert!(%RestoreRun{backup_job_id: kept.id, status: :running})
    Repo.insert!(%Hold{kind: :backup, deployment_ids: [photos.id]})

    Repo.insert!(%Deployments.Release{
      tenant_id: space.id,
      app_template_id: notes.app_template_id,
      deployment_id: notes.id,
      status: :provisioning,
      lease_owner: "the machine that is gone",
      lease_expires_at: ~U[2026-12-01 00:00:00Z]
    })

    insert_metric!()
    %{photos: photos, kept: kept, going: going}
  end

  defp insert_metric! do
    Repo.query!(
      "INSERT INTO metric_samples (recorded_at, source, metric, value) VALUES (now(), 'host', 'cpu', 1)"
    )
  end

  defp back_up!(trigger \\ :manual) do
    {:ok, backup} = Instance.request_backup()
    backup = backup |> Ecto.Changeset.change(trigger: trigger) |> Repo.update!()
    {:ok, running} = Instance.start_run(backup)
    {:ok, %{status: :completed} = ended} = Instance.run(running)
    ended
  end

  # -- the new one --

  # One connection, as the command has: any other is somebody using the database.
  defp new_machine!(server, base) do
    System.put_env("HOMELAB_SECRETS_DIR", Path.join(base, "new-secrets"))
    DaemonPostgres.use!(Keyword.put(server, :pool_size, 1))
  end

  # A user who is not a superuser, with a database of the same name.
  defp plain_user!(server, name \\ "plain") do
    DaemonPostgres.query!(server, [
      "CREATE ROLE #{name} LOGIN PASSWORD 'plain'",
      "CREATE DATABASE #{name} OWNER #{name}"
    ])

    Keyword.merge(server, username: name, password: "plain", database: name)
  end

  defp restore(manifest, target, config, key) do
    with {:ok, server} <- Restore.check(),
         {:ok, plan} <- Restore.prepare(manifest, target, config, key, server),
         do: Restore.finish(plan)
  end

  # The command, given one answer a line.
  defp converse(answers) do
    test = self()
    input = Enum.map_join(answers, &(&1 <> "\n"))

    output =
      capture_io([input: input], fn -> send(test, {:result, Release.Restore.converse()}) end)

    assert_received {:result, result}
    {result, output}
  end

  defp helpers! do
    filters = URI.encode_www_form(~s({"label":["homelab.helper"]}))
    {:ok, containers} = Client.get("/containers/json?all=true&filters=#{filters}")
    containers
  end

  defp hypertables do
    %{rows: rows} =
      Repo.query!("SELECT hypertable_name::text FROM timescaledb_information.hypertables")

    List.flatten(rows)
  end

  test "HIAB's own TimescaleDB, onto a machine where HIAB has started once", ctx do
    {:ok, key} = Keys.read()
    lost = DaemonPostgres.timescaledb() |> DaemonPostgres.start!()
    lost |> DaemonPostgres.use!() |> DaemonPostgres.migrate!()
    ids = fill!()
    :ok = Deployments.Environment.put_platform(ids.photos.id, "DB_PASSWORD", "a password")
    :ok = KeyCheck.record!()
    migrated = Database.migrations()
    backup = back_up!(:scheduled)

    new = DaemonPostgres.timescaledb() |> DaemonPostgres.start!()
    DaemonPostgres.first_start!(new)
    new_machine!(new, ctx.base)
    secrets = Path.join(ctx.base, "new-secrets")
    File.mkdir_p!(secrets)
    machines_key = "the key this machine made"
    File.write!(Path.join(secrets, "secret_key_base"), machines_key)

    assert Repo.aggregate(Tenant, :count) == 0
    assert hypertables() == ["metric_samples"]

    # One that cannot be read is in nobody's way. Its name clears a terminal.
    damaged = "_homelab/20261231T000000Z-9-0a0b0c0d\e[2J"
    frames = &Path.join([ctx.backup_root, &1, "frames"])

    for {object, contents} <- [{damaged, "an archive"}, {damaged <> ".manifest", "{"}] do
      File.mkdir_p!(frames.(object))
      File.write!(Path.join(frames.(object), "00000000"), contents)
    end

    {:ok, output} =
      with_key(machines_key, fn -> converse([Keys.format(key), "1", ctx.backup_root, "1"]) end)

    for object <- [damaged, damaged <> ".manifest"],
        do: File.rm_rf!(Path.join(ctx.backup_root, object))

    assert output =~ ~S(Not listed: _homelab/20261231T000000Z-9-0a0b0c0d\e[2J. )
    refute output =~ "\e"
    assert [_only] = Regex.scan(~r/^  \d  \d{4}-/m, output)
    assert output =~ "Restored: HIAB as it was on"
    assert output =~ "Spaces: 1. Apps: 2."
    assert output =~ ~r/daily backups are now off.*\n  Photos\n/
    assert output =~ ~r/being deployed.*\n  Notes\n/
    assert output =~ "The orphan sweep was armed"
    refute output =~ "HIAB's settings write backups to"
    assert output =~ ~r/If it lists your apps.*do not restore them.*If it lists none of them/s

    # HIAB starts, with connections of its own.
    DaemonPostgres.use!(new)

    # The records, and the password in them with the key that came with it.
    assert [%{name: "Orchard"}] = Repo.all(Tenant)
    assert Repo.aggregate(Deployments.Deployment, :count) == 2
    secret = Application.fetch_env!(:homelab, HomelabWeb.Endpoint)[:secret_key_base]
    assert File.read!(Path.join(secrets, "secret_key_base")) == secret
    assert KeyCheck.verify!() == :ok
    assert_raise RuntimeError, fn -> with_key(machines_key, &KeyCheck.verify!/0) end
    assert env_of(ids.photos) == %{"DB_PASSWORD" => "a password"}
    assert {:ok, ^key} = Keys.read()
    Settings.evict("oidc_client_secret")
    assert Settings.get("oidc_client_secret") == "it's a secret"

    assert [aside] = Path.wildcard(Path.join(secrets, "secret_key_base.before-restore-*"))
    assert File.read!(aside) == machines_key
    assert output =~ aside

    # What was so while the backup was made and is not any more.
    assert %{enabled: false, next_run_at: nil} = Repo.one(BackupSchedule)
    assert Repo.get(BackupJob, ids.kept.id).status == :completed
    assert %{status: :failed, error_message: why} = Repo.get(BackupJob, ids.going.id)
    assert why =~ "restored from a backup made while this was going on"
    assert %{status: :failed} = Repo.one(RestoreRun)
    assert %{released_at: %DateTime{}} = Repo.one(Hold)

    assert %{status: :failed, lease_owner: nil, lease_expires_at: nil} =
             Repo.one(Deployments.Release)

    assert %{rows: [["sever_only"]]} = setting("reconciler_sweep_mode")

    # The HIAB that made the backups may still be there, and this one deletes none of them.
    assert Repo.all(Backup) == []
    assert {:unprotected, :never_completed} = Instance.protection(DateTime.utc_now())
    {:ok, _} = Settings.set(Retention.settings_keys().daily, "1")
    {:ok, _} = Settings.set(Retention.settings_keys().weekly, "0")
    {:ok, _} = Instance.put_schedule(%{enabled: true})
    mine = back_up!(:scheduled)
    assert Instance.prune() == []

    assert {:ok, stored} = Instance.stored(LocalDisk, ctx.config, key)
    assert Enum.map(stored, & &1["key"]) == [mine.archive_key, backup.archive_key]

    {:ok, _} = Backups.put_schedule(ids.photos.id, %{enabled: true})
    tomorrow = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)

    insert(:backup_job,
      deployment: ids.photos,
      status: :completed,
      trigger: :scheduled,
      completed_at: tomorrow
    )

    assert Retention.prune(ids.photos.id) == []
    assert Repo.get(BackupJob, ids.kept.id).prune_blocked =~ "before HIAB was restored"

    # The charts start empty, on a table that still splits by time.
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM metric_samples")
    assert hypertables() == ["metric_samples"]
    insert_metric!()
    assert %{rows: [[1]]} = Repo.query!("SELECT count(*) FROM timescaledb_information.chunks")

    assert Database.migrations() == migrated
    assert helpers!() == []

    # It is in use now.
    assert {:error, {:database_not_empty, found}} = Restore.check()
    assert Keyword.take(found, [:space, :app, :user]) == [space: 1, app: 2, user: 1]
  end

  defp setting(key), do: Repo.query!("SELECT value FROM system_settings WHERE key = $1", [key])

  test "an operator's Postgres 16 onto their Postgres 17, neither user a superuser, from S3",
       ctx do
    s3 = FakeS3.start!()
    FakeS3.configure!(s3)
    {:ok, key} = Keys.read()

    lost = "postgres:16-alpine" |> DaemonPostgres.start!() |> plain_user!("before")
    lost |> DaemonPostgres.use!() |> DaemonPostgres.migrate!()
    fill!()
    backup = back_up!()

    # HIAB has never started on this one, so it has no tables.
    new = "postgres:17-alpine" |> DaemonPostgres.start!() |> plain_user!()
    new_machine!(new, ctx.base)
    assert Database.tables() == []

    assert {:ok, summary} =
             restore(backup.manifest, Homelab.Backups.Targets.S3, s3, key)

    assert summary.schedules_off == ["Photos"]
    assert summary.set_aside == []
    assert [%{name: "Orchard"}] = Repo.all(Tenant)

    assert %{rows: [["plain"]]} =
             Repo.query!("SELECT tableowner::text FROM pg_tables WHERE tablename = 'tenants'")

    assert helpers!() == []
  end

  # Such a database has a table under its former name, and readable variables.
  test "a backup from before the variables were encrypted, which the next start migrates", ctx do
    {:ok, key} = Keys.read()
    encrypting = [20_261_231_031_956, 20_261_231_031_958]
    lost = DaemonPostgres.start!("postgres:17-alpine")
    lost |> DaemonPostgres.use!() |> DaemonPostgres.migrate!(except: encrypting)
    %{photos: %{id: photos}} = fill!()

    Repo.query!("UPDATE deployments SET env_overrides = $1 WHERE id = $2", [
      %{"TITLE" => "Family"},
      photos
    ])

    Repo.query!(
      "INSERT INTO deployment_secrets (deployment_id, key, value, inserted_at, updated_at) " <>
        "VALUES ($1, 'DB_PASSWORD', $2, now(), now())",
      [photos, Crypto.encrypt("a password")]
    )

    backup = back_up!()

    # The new machine's own HIAB was last started before the change too.
    DaemonPostgres.query!(lost, "CREATE DATABASE new")
    new = Keyword.put(lost, :database, "new")
    DaemonPostgres.first_start!(new, except: encrypting)
    new_machine!(new, ctx.base)

    assert {:ok, %{schedules_off: ["Photos"]}} =
             restore(backup.manifest, LocalDisk, ctx.config, key)

    assert %{enabled: false} = Repo.one(BackupSchedule)

    started = DaemonPostgres.use!(new)
    assert KeyCheck.verify!() == :ok
    DaemonPostgres.migrate!(started)
    assert env_of(photos) == %{"DB_PASSWORD" => "a password", "TITLE" => "Family"}
    assert encrypting -- Database.migrations() == []
  end

  test "a backup whose key does not open its own database leaves an empty one", ctx do
    {:ok, key} = Keys.read()
    lost = DaemonPostgres.start!("postgres:17-alpine")
    lost |> DaemonPostgres.use!() |> DaemonPostgres.migrate!()
    fill!()
    :ok = KeyCheck.record!()
    backup = with_key("another key", &back_up!/0)

    DaemonPostgres.query!(lost, "CREATE DATABASE new")
    new_machine!(Keyword.put(lost, :database, "new"), ctx.base)

    assert restore(backup.manifest, LocalDisk, ctx.config, key) ==
             {:error, :backup_key_does_not_fit}

    assert Database.tables() == [Database.restore_marker()]
    assert helpers!() == []
  end

  describe "is refused, with nothing changed," do
    setup ctx do
      {:ok, key} = Keys.read()
      server = DaemonPostgres.start!(DaemonPostgres.timescaledb())
      server |> DaemonPostgres.use!() |> DaemonPostgres.migrate!()
      :ok = Keys.mark_escrowed()
      backup = back_up!()

      %{
        key: key,
        backup: backup,
        timescaledb: server,
        target: LocalDisk,
        config: ctx.config
      }
    end

    test "by an older server", ctx do
      "postgres:16-alpine" |> DaemonPostgres.start!() |> new_machine!(ctx.base)

      assert restore(ctx.backup.manifest, ctx.target, ctx.config, ctx.key) ==
               {:error, {:postgres_older, 17, 16}}
    end

    test "while something else uses the database", ctx do
      new = ctx.timescaledb |> plain_user!()
      new_machine!(new, ctx.base)
      assert {:ok, _} = Restore.check()

      {:ok, hiab} = Postgrex.start_link(Keyword.put(new, :pool_size, 1))
      Postgrex.query!(hiab, "SELECT 1", [])
      assert Restore.check() == {:error, {:database_in_use, 1}}
    end
  end

  test "the command asks again for what it cannot use, and ends when there is no answer", ctx do
    {:ok, key} = Keys.read()
    server = DaemonPostgres.start!("postgres:17-alpine")
    new_machine!(server, ctx.base)
    empty = Path.join(ctx.base, "empty")
    <<first, rest::binary>> = right = Keys.format(key)
    mistyped = <<if(first == ?A, do: ?B, else: ?A), rest::binary>>

    {result, output} =
      converse(
        ["hunter2", mistyped, right, "3", "1", "backups"] ++
          ["2", "s3.example.com", "backups", "", "", "an id", "a secret", "1", empty]
      )

    assert result == :error
    assert output =~ "That is not a recovery key."
    assert output =~ "That key has a character wrong somewhere."
    assert output =~ "backups is not an absolute"
    assert output =~ "s3.example.com does not start with https://"
    assert output =~ "There are no backups of HIAB at #{empty}."

    {result, output} = converse([right])
    assert result == :error
    assert output =~ "There was no answer, so nothing was restored."
    assert Database.tables() == []
  end

  test "the command says that it waits for storage that takes its time", ctx do
    {:ok, key} = Keys.read()
    "postgres:17-alpine" |> DaemonPostgres.start!() |> new_machine!(ctx.base)
    s3 = FakeS3.start!()
    test = self()

    FakeS3.refuse(s3, fn _method, _key ->
      send(test, {:listing, self()})

      receive do
        :answer -> false
      end
    end)

    answers =
      [Keys.format(key), "2", s3.endpoint, s3.bucket, "", "", s3.access_key_id, "a secret"]

    {:ok, out} = StringIO.open(Enum.map_join(answers, &(&1 <> "\n")))
    repo = Repo.get_dynamic_repo()

    command =
      Task.async(fn ->
        Process.group_leader(self(), out)
        Repo.put_dynamic_repo(repo)
        Release.Restore.converse(say_waiting_every: 20)
      end)

    assert_receive {:listing, server}, 20_000
    await_output(out, "Looking for backups of HIAB…\nStill waiting for the storage…\nStill")
    send(server, :answer)

    assert Task.await(command) == :error
    {_input, output} = StringIO.contents(out)
    assert output =~ "There are no backups of HIAB at backups at #{s3.endpoint}."
  end

  describe "the command says so and leaves no container behind" do
    setup ctx do
      {:ok, key} = Keys.read()
      s3 = FakeS3.start!()
      lost = DaemonPostgres.start!("postgres:17-alpine")
      lost |> DaemonPostgres.use!() |> DaemonPostgres.migrate!()
      FakeS3.configure!(s3)
      :ok = Keys.mark_escrowed()
      %{status: :completed} = back_up!()

      new = DaemonPostgres.start!("postgres:17-alpine")
      new_machine!(new, ctx.base)

      answers = fn key ->
        [Keys.format(key), "2", s3.endpoint, s3.bucket, "", s3.prefix, "an id", "a secret", ""]
      end

      %{key: key, s3: s3, new: new, answers: answers}
    end

    # The archive is read once before there is a container, and once more into it.
    defp on_second_read(s3, fun) do
      reads = :counters.new(1, [])

      FakeS3.refuse(s3, fn method, key ->
        if method == "GET" and key =~ "_homelab/" and not String.ends_with?(key, ".manifest"),
          do: :counters.add(reads, 1, 1)

        :counters.get(reads, 1) == 2 and fun.()
      end)
    end

    test "when the storage stops giving the archive", ctx do
      on_second_read(ctx.s3, fn -> true end)

      {result, output} = converse(ctx.answers.(ctx.key))
      assert result == :error
      assert output =~ "The storage refused to give the archive (403)."
      assert helpers!() == []
      assert Database.tables() == []

      FakeS3.refuse(ctx.s3, fn _method, _key -> false end)
      assert {:ok, _} = converse(ctx.answers.(ctx.key))
      assert helpers!() == []
    end

    test "when the database stops", ctx do
      on_second_read(ctx.s3, fn ->
        DaemonPostgres.stop!(ctx.new)
        false
      end)

      {result, output} = converse(ctx.answers.(ctx.key))
      assert result == :error
      assert output =~ "HIAB's database stopped answering."
      assert helpers!() == []
    end

    test "when the key is another install's", ctx do
      {result, output} = converse(ctx.answers.(:crypto.strong_rand_bytes(32)))
      assert result == :error
      assert output =~ "The recovery key you typed is not the one these backups were made under."
      assert helpers!() == []
    end
  end

  defp await_output(out, text, attempts \\ 500) do
    {_input, output} = StringIO.contents(out)

    cond do
      output =~ text ->
        :ok

      attempts == 0 ->
        flunk("The command never said #{inspect(text)}:\n#{output}")

      true ->
        receive do
        after
          10 -> await_output(out, text, attempts - 1)
        end
    end
  end

  # `Database.migrations/0` takes two connections.
  defp migrated, do: Repo.query!("SELECT version FROM schema_migrations ORDER BY 1").rows

  # The statements run on the database as it is, so the server says itself what it cannot do.
  test "a backup that this database cannot take is refused with nothing changed", ctx do
    {:ok, key} = Keys.read()
    lost = DaemonPostgres.start!("postgres:17-alpine")
    lost |> DaemonPostgres.use!() |> DaemonPostgres.migrate!()
    fill!()

    DaemonPostgres.query!(lost, [
      "CREATE EXTENSION citext",
      "ALTER TABLE tenants ADD COLUMN motto citext"
    ])

    broken = back_up!()

    DaemonPostgres.query!(lost, "CREATE DATABASE new")
    new = Keyword.put(lost, :database, "new")
    DaemonPostgres.first_start!(new)
    new_machine!(new, ctx.base)
    had = {Database.tables(), migrated()}

    {:ok, server} = Restore.check()

    assert {:error, {:restore_would_fail, {:helper_failed, _, output}} = reason} =
             Restore.prepare(broken.manifest, LocalDisk, ctx.config, key, server)

    assert output =~ ~s(type "public.citext" does not exist)
    assert Failure.describe(reason).summary =~ "Nothing was changed."
    assert {Database.tables(), migrated()} == had
    refute Keys.provisioned?()
    assert helpers!() == []

    # With what it lacked, the same database takes it.
    DaemonPostgres.query!(new, "CREATE EXTENSION citext")
    assert {:ok, %{spaces: 1}} = restore(broken.manifest, LocalDisk, ctx.config, key)
  end

  describe "a backup from TimescaleDB" do
    setup do
      {:ok, key} = Keys.read()
      server = DaemonPostgres.start!(DaemonPostgres.timescaledb())
      server |> DaemonPostgres.use!() |> DaemonPostgres.migrate!()
      fill!()
      %{key: key, backup: back_up!(), timescaledb: server}
    end

    defp metrics do
      insert_metric!()
      %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM metric_samples")
      count
    end

    test "goes onto a server without it, for a user who is not a superuser", ctx do
      "postgres:17-alpine" |> DaemonPostgres.start!() |> plain_user!() |> new_machine!(ctx.base)

      assert {:ok, %{apps: 2}} = restore(ctx.backup.manifest, LocalDisk, ctx.config, ctx.key)
      assert metrics() == 1
    end

    test "is split by time again for a user who is not a superuser", ctx do
      ctx.timescaledb |> plain_user!() |> new_machine!(ctx.base)
      assert Database.timescaledb() == :installed

      assert {:ok, %{apps: 2}} = restore(ctx.backup.manifest, LocalDisk, ctx.config, ctx.key)
      assert hypertables() == ["metric_samples"]
      assert metrics() == 1
    end

    test "is split by time where the extension has to be made first", ctx do
      DaemonPostgres.query!(ctx.timescaledb, "CREATE DATABASE bare TEMPLATE template0")
      ctx.timescaledb |> Keyword.put(:database, "bare") |> new_machine!(ctx.base)
      assert Database.timescaledb() == :creatable

      assert {:ok, %{apps: 2}} = restore(ctx.backup.manifest, LocalDisk, ctx.config, ctx.key)
      assert Database.timescaledb() == :installed
      assert hypertables() == ["metric_samples"]
      assert metrics() == 1
    end
  end

  describe "a table of somebody else's in another schema, that uses TimescaleDB," do
    setup ctx do
      {:ok, key} = Keys.read()
      server = DaemonPostgres.start!(DaemonPostgres.timescaledb())
      server |> DaemonPostgres.use!() |> DaemonPostgres.migrate!()
      :ok = Keys.mark_escrowed()
      backup = back_up!()

      DaemonPostgres.query!(server, "CREATE DATABASE shared")
      shared = Keyword.put(server, :database, "shared")
      DaemonPostgres.first_start!(shared)
      new_machine!(shared, ctx.base)
      %{key: key, backup: backup, shared: shared}
    end

    defp add_readings!(shared) do
      DaemonPostgres.query!(shared, [
        "CREATE SCHEMA garden",
        "CREATE TABLE garden.readings (at timestamptz NOT NULL, value int)",
        "SELECT create_hypertable('garden.readings', 'at')",
        "INSERT INTO garden.readings SELECT now() - n * interval '1 day', n FROM generate_series(1, 1000) n"
      ])
    end

    defp readings do
      %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM garden.readings")
      count
    end

    test "is named, and keeps its rows", ctx do
      add_readings!(ctx.shared)

      assert restore(ctx.backup.manifest, LocalDisk, ctx.config, ctx.key) ==
               {:error, {:database_not_hiabs, ["garden.readings"]}}

      assert readings() == 1000
    end

    # Reading the backup takes as long as it is large, and this is after that.
    test "keeps them when it comes after the database was looked at", ctx do
      {:ok, server} = Restore.check()

      {:ok, plan} =
        Restore.prepare(ctx.backup.manifest, LocalDisk, ctx.config, ctx.key, server)

      own = Database.tables()
      add_readings!(ctx.shared)

      # The look that comes in the same transaction as the drop, without the one before it.
      assert PostgresTools.clear(plan.helper, own) ==
               {:error, {:database_not_hiabs, ["garden.readings"]}}

      assert Restore.finish(plan) == {:error, {:database_not_hiabs, ["garden.readings"]}}
      assert readings() == 1000
      assert Database.tables() == own
      assert helpers!() == []
    end
  end
end
