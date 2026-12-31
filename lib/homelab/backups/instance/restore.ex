defmodule Homelab.Backups.Instance.Restore do
  @moduledoc """
  Puts a backup of HIAB itself (`Homelab.Backups.Instance`) back into an empty database.

  It runs while HIAB does not, from `Homelab.Release.Restore`, so it uses the Repo and
  Docker and nothing else HIAB starts, Settings included.

  Three steps, each refusing before anything has changed:

    * `check/0` - this install is one a backup can be restored into: its database holds
      none of the operator's records, nobody else is using it, and its secrets are kept.
    * `prepare/5` - the backup is whole and opens with the recovery key, this HIAB and this
      server can take it, and its dump has been turned into SQL.
    * `finish/1` - the database is emptied, the keys are put in the secrets directory, and
      then the database is filled, in one transaction. One that fails or is cut off leaves
      the database empty and marked as such, so the command can be run again and HIAB does
      not start on it (`Homelab.Backups.Instance.Interrupted`).

  The SQL ends by setting right what a copy of a running HIAB says that is no longer so.
  Every app's schedule is turned off: an app that is deployed again before its data is
  restored has new, empty volumes, and a schedule would back those up every day until
  retention had deleted the good backups. What was in flight is failed. The orphan sweep is
  taken back to `sever_only` when it was `armed`, because a container made after the backup
  is an orphan to the restored database.

  The HIAB that made the backup may still be running, writing to the same destination. A
  HIAB deletes only backups it made itself, so the restored one forgets the backups of HIAB
  that came with it, and its retention leaves alone those of the apps, which their restores
  need.
  """

  alias Homelab.Backups.{Archive, Failure, Keys, ReadError, TargetConfig}
  alias Homelab.Backups.Instance.{Bundle, Database, Interrupted, PostgresTools}
  alias Homelab.Backups.Targets.LocalDisk
  alias Homelab.Crypto.KeyCheck
  alias Homelab.Docker.HelperContainer
  alias Homelab.Infrastructure
  alias Homelab.Repo

  # A HIAB that was last started before a table was renamed still has it.
  @former_tables ["deployment_secrets"]

  @in_flight_releases "('planning', 'provisioning', 'rolling_back')"
  @sweep_armed "key = 'reconciler_sweep_mode' AND value = 'armed'"

  @enforce_keys [:about, :secret_key_base, :recovery_key, :helper]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}

  @typedoc """
  What was restored, and what is not as it was in the backup: the apps whose schedules were
  on and are off, the apps whose deploys were going and are failed, and whether the orphan
  sweep was `armed` and is not. `destination` has the settings of the backup destination
  HIAB now has, credentials left out, and `set_aside` the key files that were here.
  """
  @type summary :: %{
          created_at: String.t(),
          spaces: non_neg_integer(),
          apps: non_neg_integer(),
          schedules_off: [String.t()],
          deploys_failed: [String.t()],
          sweep_disarmed?: boolean(),
          destination: %{String.t() => String.t()},
          set_aside: [String.t()]
        }

  # -- is this install one to restore into --

  @doc """
  Whether this install can take a backup. Changes nothing, but ends a restore into it that
  was cut off, which holds the locks this has to look past.
  """
  @spec check() :: {:ok, Database.server()} | {:error, term()}
  def check do
    with :ok <- secrets_kept(),
         {:ok, server} <- Database.server(),
         :ok <- Interrupted.end_restore(),
         :ok <- empty(),
         :ok <- not_in_use() do
      {:ok, server}
    end
  end

  # The command's container is removed when it ends, and what it wrote with it.
  defp secrets_kept do
    dir = secrets_dir()

    if Infrastructure.containerized?() and not LocalDisk.kept?(dir),
      do: {:error, {:secrets_not_kept, dir}},
      else: :ok
  end

  defp not_in_use do
    case Database.other_connections() do
      0 -> :ok
      count -> {:error, {:database_in_use, count}}
    end
  end

  # HIAB migrates its database at every start, and a seeded one has a space and a finished
  # setup before anyone has seen it. So an empty database is one with no records an
  # operator made, and nothing in any schema that is not HIAB's.
  defp empty do
    case {Database.others(hiab_tables()), Database.tables() -- [Database.restore_marker()]} do
      {[_ | _] = others, _tables} -> {:error, {:database_not_hiabs, others}}
      {[], []} -> :ok
      {[], _tables} -> no_records()
    end
  end

  defp hiab_tables do
    {:ok, modules} = :application.get_key(:homelab, :modules)

    schemas =
      for module <- modules,
          Code.ensure_loaded?(module) and function_exported?(module, :__schema__, 1),
          table = module.__schema__(:source),
          do: table

    ["schema_migrations", Database.restore_marker() | @former_tables] ++ schemas
  end

  defp no_records do
    seeded? = System.get_env("HOMELAB_SEED_SETUP") == "true"
    unseeded_spaces = if seeded?, do: "WHERE slug <> 'development'", else: ""

    counts = [
      space: count("tenants #{unseeded_spaces}"),
      app: count("deployments"),
      "app template": count("app_templates"),
      user: count("users"),
      "finished setup":
        if(seeded?,
          do: 0,
          else: count("system_settings WHERE key = 'setup_completed' AND value = 'true'")
        )
    ]

    case Enum.reject(counts, fn {_what, count} -> count == 0 end) do
      [] -> :ok
      found -> {:error, {:database_not_empty, found}}
    end
  end

  defp count(from) do
    %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM #{from}")
    count
  end

  # -- is this backup one to restore --

  @doc """
  Reads the whole of the backup `manifest` describes, checks that it can be restored here,
  and has its SQL ready in a container. Changes nothing. A plan that is not finished has to
  be discarded (`discard/1`).
  """
  @spec prepare(map(), module(), map(), binary(), Database.server()) ::
          {:ok, t()} | {:error, term()}
  def prepare(manifest, target, config, recovery_key, server) do
    with {:ok, chunks} <-
           Archive.read(manifest, target, config, master_key: Keys.bundle_key(recovery_key)),
         {:ok, %{about: about, secret_key_base: secret, head_bytes: head}} <- read(chunks),
         :ok <- known_version(about),
         :ok <- same_secret(secret),
         :ok <- server_fits(about, server),
         {:ok, helper} <-
           PostgresTools.create(Database.connection(), server.major, "instance-restore") do
      plan = %__MODULE__{
        about: about,
        secret_key_base: secret,
        recovery_key: recovery_key,
        helper: helper
      }

      case PostgresTools.load(helper, Bundle.dump_tar(chunks, head)) do
        :ok ->
          {:ok, plan}

        {:error, reason} ->
          _ = discard(plan)
          {:error, reason}
      end
    end
  end

  defp read(chunks) do
    Bundle.read(chunks)
  rescue
    error in ReadError -> {:error, error.reason}
    error -> {:error, {:archive_exception, Exception.message(error)}}
  end

  defp known_version(about) do
    if about["migrations"] -- migrations() == [],
      do: :ok,
      else: {:error, {:backup_newer, about["hiab_version"], version()}}
  end

  defp migrations do
    for path <- Repo |> Ecto.Migrator.migrations_path() |> Path.join("*.exs") |> Path.wildcard(),
        {version, "_" <> _name} <- [path |> Path.basename() |> Integer.parse()],
        do: version
  end

  defp version, do: to_string(Application.spec(:homelab, :vsn))

  # Set in the environment, the key wins over the file a restore writes.
  defp same_secret(secret) do
    case System.get_env("SECRET_KEY_BASE") do
      nil -> :ok
      ^secret -> :ok
      _other -> {:error, :secret_key_base_differs}
    end
  end

  defp server_fits(%{"postgres_major" => from, "timescaledb" => timescaledb}, server) do
    cond do
      server.major < from ->
        {:error, {:postgres_older, from, server.major}}

      is_nil(timescaledb) ->
        :ok

      timescaledb not in Database.timescaledb_versions() ->
        {:error, {:timescaledb_missing, timescaledb}}

      not server.superuser? ->
        {:error, {:timescaledb_needs_superuser, Database.connection().user}}

      true ->
        :ok
    end
  end

  @doc "Removes the container of a plan, and the copy of the database in it."
  @spec discard(t()) :: :ok | {:error, term()}
  def discard(%__MODULE__{helper: helper}), do: HelperContainer.remove(helper)

  # -- restoring it --

  @doc """
  Restores what `prepare/5` prepared, and removes its container. The keys go first: with
  the records there and the wrong key beside them, HIAB could not read a password.
  """
  @spec finish(t()) :: {:ok, summary()} | {:error, term()}
  def finish(%__MODULE__{about: about} = plan) do
    timescaledb = about["timescaledb"]

    with :ok <- empty(),
         :ok <- not_in_use(),
         own = Enum.filter(Database.tables(), &(&1 in hiab_tables())),
         :ok <- PostgresTools.clear(plan.helper, own, timescaledb),
         {:ok, set_aside} <- install_keys(plan),
         {:ok, output} <-
           PostgresTools.restore(plan.helper, timescaledb, report() <> settle()),
         :ok <- key_fits(plan) do
      {:ok, summary(output, about, set_aside)}
    end
  after
    discard(plan)
  end

  # HIAB would not start on records that the key beside them does not open.
  defp key_fits(plan) do
    if Database.on_new_connection(fn -> KeyCheck.passes?(plan.secret_key_base) end) do
      :ok
    else
      with :ok <- PostgresTools.clear(plan.helper, Database.tables(), plan.about["timescaledb"]),
           do: {:error, :backup_key_does_not_fit}
    end
  end

  defp install_keys(plan) do
    # Set in the environment, the key is the backup's: `prepare/5` compared them.
    secret =
      if System.get_env("SECRET_KEY_BASE"),
        do: [],
        else: [{"secret_key_base", plan.secret_key_base}]

    files = [{Path.basename(Keys.key_path()), Keys.format(plan.recovery_key)} | secret]

    Enum.reduce_while(files, {:ok, []}, fn {name, contents}, {:ok, set_aside} ->
      case install(Path.join(secrets_dir(), name), contents) do
        {:ok, moved} -> {:cont, {:ok, set_aside ++ moved}}
        {:error, reason} -> {:halt, {:error, {:key_not_written, name, reason}}}
      end
    end)
  end

  # A key that was here may still be the only one that opens something else, so it is moved
  # aside and not written over.
  defp install(path, contents) do
    new = path <> ".restoring"

    with {:ok, moved} <- set_aside(path, contents),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(new, contents),
         :ok <- File.chmod(new, 0o600),
         :ok <- File.rename(new, path) do
      {:ok, moved}
    end
  end

  defp set_aside(path, contents) do
    case File.read(path) do
      {:error, :enoent} ->
        {:ok, []}

      {:ok, existing} ->
        if String.trim(existing) == contents, do: {:ok, []}, else: move_aside(path)

      error ->
        error
    end
  end

  defp move_aside(path) do
    aside = "#{path}.before-restore-#{Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")}"
    with :ok <- File.rename(path, aside), do: {:ok, [aside]}
  end

  defp secrets_dir, do: Path.dirname(Keys.key_path())

  @report "restored="

  # Prints `t:summary/0` as the database has it before `settle/1`.
  defp report do
    settings = TargetConfig.settings_keys()

    destination =
      [settings.kind, settings.root] ++
        Map.values(Map.take(settings.s3, [:endpoint, :bucket, :prefix]))

    """
    \\o
    SELECT '#{@report}' || json_build_object(
      'spaces', (SELECT count(*) FROM tenants),
      'apps', (SELECT count(*) FROM deployments),
      'schedules_off', (#{app_names("backup_schedules", "o.enabled")}),
      'deploys_failed', (#{app_names("releases", "o.status IN #{@in_flight_releases}")}),
      'sweep_armed', (SELECT count(*) FROM system_settings WHERE #{@sweep_armed}),
      'destination', (SELECT coalesce(json_object_agg(key, value), '{}') FROM system_settings
                      WHERE key IN (#{Enum.map_join(destination, ", ", &literal/1)}))
    );
    \\o /dev/null
    """
  end

  defp app_names(table, condition) do
    """
    SELECT coalesce(json_agg(DISTINCT t.name), '[]') FROM #{table} o
      JOIN deployments d ON d.id = o.deployment_id
      JOIN app_templates t ON t.id = d.app_template_id
      WHERE #{condition}
    """
  end

  defp summary(output, about, set_aside) do
    [_, report] = String.split(output, @report, parts: 2)
    report = report |> String.split("\n", parts: 2) |> hd() |> Jason.decode!()

    %{
      created_at: about["created_at"],
      spaces: report["spaces"],
      apps: report["apps"],
      schedules_off: report["schedules_off"],
      deploys_failed: report["deploys_failed"],
      sweep_disarmed?: report["sweep_armed"] > 0,
      destination: report["destination"],
      set_aside: set_aside
    }
  end

  @not_its_own "It was made before HIAB was restored, and the HIAB that made it may still be using it."

  # What the dump says about the moment it was made, and is no longer so. The names are the
  # backup's own tables, and it was made by this version or an older one.
  defp settle do
    interrupted = literal(Failure.to_message(:interrupted_by_restore))

    """
    UPDATE backup_schedules SET enabled = false, next_run_at = NULL WHERE enabled;
    UPDATE instance_backup_schedules SET next_run_at = NULL;
    UPDATE backup_jobs SET status = 'failed', completed_at = now(), error_message = #{interrupted}
      WHERE status IN ('pending', 'running');
    UPDATE backup_jobs SET unfinished = NULL, archive_state = 'unchecked';
    UPDATE backup_restores SET status = 'failed', completed_at = now(), error_message = #{interrupted}
      WHERE status IN ('pending', 'running');
    UPDATE backup_holds SET released_at = now() WHERE released_at IS NULL;
    DELETE FROM instance_backups;
    UPDATE backup_jobs SET prune_blocked = #{literal(@not_its_own)}
      WHERE status = 'completed' AND prune_blocked IS NULL;
    UPDATE releases SET status = 'failed', lease_owner = NULL, lease_expires_at = NULL,
        error_message = #{interrupted}
      WHERE status IN #{@in_flight_releases};
    UPDATE system_settings SET value = 'sever_only' WHERE #{@sweep_armed};
    """
  end

  defp literal(text), do: Database.literal(text)
end
