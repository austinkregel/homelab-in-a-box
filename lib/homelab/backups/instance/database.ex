defmodule Homelab.Backups.Instance.Database do
  @moduledoc """
  HIAB's own database, as backing it up and restoring it see it: how to connect to it, and
  what kind of server it is. Whether HIAB runs that server or the operator does
  (`DATABASE_URL`) makes no difference here.
  """

  alias Homelab.Repo

  @type connection :: %{
          host: String.t(),
          port: pos_integer(),
          user: String.t(),
          database: String.t(),
          password: String.t(),
          tls?: boolean()
        }

  @type server :: %{major: pos_integer(), size_bytes: non_neg_integer()}

  @type timescaledb :: :installed | :creatable | :none

  # A HIAB that was last started before a table was renamed still has it.
  @former_tables ["deployment_secrets"]

  @doc "How the Repo connects, from its configuration."
  @spec connection(keyword()) :: connection()
  def connection(config \\ Repo.config()) do
    %{
      host: Keyword.fetch!(config, :hostname),
      port: Keyword.get(config, :port, 5432),
      user: Keyword.fetch!(config, :username),
      database: Keyword.fetch!(config, :database),
      password: Keyword.get(config, :password) || "",
      tls?: Keyword.get(config, :ssl, false) != false
    }
  end

  @doc "Asks the server what it is."
  @spec server() :: {:ok, server()} | {:error, term()}
  def server do
    query = """
    SELECT current_setting('server_version_num')::int / 10000,
           pg_database_size(current_database())
    """

    case Repo.query(query) do
      {:ok, %{rows: [[major, size_bytes]]}} ->
        {:ok, %{major: major, size_bytes: size_bytes}}

      {:error, reason} ->
        {:error, {:database_unanswered, Exception.message(reason)}}
    end
  end

  @doc """
  Whether tables here can be split by time with TimescaleDB: it is `:installed` in this
  database, `:creatable` by the user HIAB connects as, or `:none`. A server that did not
  load its library at its start cannot create it, and has none of its settings.
  """
  @spec timescaledb() :: timescaledb()
  def timescaledb do
    query = """
    SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'timescaledb'),
           EXISTS (SELECT 1 FROM pg_settings WHERE name LIKE 'timescaledb.%')
           AND EXISTS (
             SELECT 1 FROM pg_available_extensions a
               JOIN pg_available_extension_versions v
                 ON v.name = a.name AND v.version = a.default_version
               JOIN pg_roles r ON r.rolname = current_user
              WHERE a.name = 'timescaledb'
                AND (r.rolsuper
                     OR ((v.trusted OR NOT v.superuser)
                         AND has_database_privilege(current_database(), 'CREATE')))
           )
    """

    case Repo.query!(query) do
      %{rows: [[true, _]]} -> :installed
      %{rows: [[false, true]]} -> :creatable
      %{rows: [[false, false]]} -> :none
    end
  end

  @doc "The tables of the database's `public` schema."
  @spec tables() :: [String.t()]
  def tables,
    do: names("SELECT tablename::text FROM pg_tables WHERE schemaname = 'public' ORDER BY 1")

  @doc """
  The names of every table HIAB has or has had, whether this database has them or not. The
  database can be shared with another application, so what HIAB dumps and drops goes by
  these.
  """
  @spec own_table_names() :: [String.t()]
  def own_table_names do
    {:ok, modules} = :application.get_key(:homelab, :modules)

    schemas =
      for module <- modules,
          Code.ensure_loaded?(module) and function_exported?(module, :__schema__, 1),
          table = module.__schema__(:source),
          do: table

    ["schema_migrations", restore_marker() | @former_tables] ++ schemas
  end

  @doc "HIAB's own tables that are in this database."
  @spec own_tables() :: [String.t()]
  def own_tables do
    names = own_table_names()
    Enum.filter(tables(), &(&1 in names))
  end

  @doc """
  Whether the `schema_migrations` here is HIAB's. Another application can have one, and a
  `users` beside it.
  """
  @spec migrated_by_hiab?() :: boolean()
  def migrated_by_hiab? do
    columns = """
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'schema_migrations' AND column_name = 'version'
    """

    ours = "SELECT 1 FROM public.schema_migrations WHERE version::text = ANY ($1) LIMIT 1"

    Repo.query!(columns).num_rows == 1 and
      Repo.query!(ours, [Enum.map(known_migrations(), &to_string/1)]).num_rows == 1
  end

  @doc "The migrations this version of HIAB has."
  @spec known_migrations() :: [integer()]
  def known_migrations do
    for path <- Repo |> Ecto.Migrator.migrations_path() |> Path.join("*.exs") |> Path.wildcard(),
        {version, "_" <> _name} <- [path |> Path.basename() |> Integer.parse()],
        do: version
  end

  @doc """
  What is in the database besides `tables` of its `public` schema: tables, views,
  sequences, functions and types in every schema, as `schema.name`. What Postgres or an
  extension made is not among them, and neither is what belongs to a table that is.
  """
  @spec others([String.t()]) :: [String.t()]
  def others(tables), do: tables |> others_query() |> names()

  @doc "The query `others/1` asks, for a script to ask it too."
  @spec others_query([String.t()]) :: String.t()
  def others_query(tables) do
    own = Enum.map_join(tables, ", ", &literal/1)

    """
    WITH objects AS (
      SELECT 'pg_class'::regclass AS catalog, oid, relnamespace AS namespace,
             relname::text AS name, relname::text AS relation
        FROM pg_class WHERE relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
      UNION ALL
      SELECT 'pg_proc'::regclass, oid, pronamespace, proname || '()', NULL FROM pg_proc
      UNION ALL
      SELECT 'pg_type'::regclass, t.oid, typnamespace, typname::text, NULL FROM pg_type t
        LEFT JOIN pg_class c ON c.oid = t.typrelid
        WHERE typtype IN ('d', 'e', 'r') OR (typtype = 'c' AND c.relkind = 'c')
    )
    SELECT DISTINCT n.nspname || '.' || o.name AS name
      FROM objects o JOIN pg_namespace n ON n.oid = o.namespace
      WHERE n.nspname <> 'information_schema' AND n.nspname !~ '^pg_'
        AND NOT (n.nspname = 'public' AND coalesce(o.relation = ANY (ARRAY[#{own}]::text[]), false))
        AND NOT EXISTS (
          SELECT 1 FROM pg_depend d WHERE
            (d.classid = o.catalog AND d.objid = o.oid AND d.deptype IN ('e', 'a', 'i'))
            OR (d.classid = 'pg_namespace'::regclass AND d.objid = n.oid AND d.deptype = 'e')
        )
      ORDER BY 1
    """
  end

  @doc "`text` as a literal in SQL."
  @spec literal(String.t()) :: String.t()
  def literal(text), do: "'" <> String.replace(text, "'", "''") <> "'"

  defp names(query) do
    %{rows: rows} = Repo.query!(query)
    List.flatten(rows)
  end

  @doc "How many other connections there are to the database as the user HIAB connects as."
  @spec other_connections() :: non_neg_integer()
  def other_connections do
    query = """
    SELECT count(*) FROM pg_stat_activity
    WHERE datname = current_database() AND usename = current_user
      AND backend_type = 'client backend' AND pid <> pg_backend_pid()
    """

    %{rows: [[count]]} = Repo.query!(query)
    count
  end

  @doc """
  The server processes of the other connections to the database, as the user HIAB connects
  as, that call themselves `application_name`.
  """
  @spec sessions(String.t()) :: [integer()]
  def sessions(application_name) do
    query = """
    SELECT pid FROM pg_stat_activity
    WHERE datname = current_database() AND usename = current_user
      AND application_name = $1 AND pid <> pg_backend_pid()
    """

    %{rows: rows} = Repo.query!(query, [application_name])
    List.flatten(rows)
  end

  @doc "Ends `sessions/1`, and waits until they have let go of what they held."
  @spec end_sessions(String.t(), non_neg_integer()) ::
          :ok | {:error, {:sessions_left, [integer()]}}
  def end_sessions(application_name, attempts \\ 100) do
    case sessions(application_name) do
      [] ->
        :ok

      left when attempts == 0 ->
        {:error, {:sessions_left, left}}

      pids ->
        Repo.query!("SELECT pg_terminate_backend(pid) FROM unnest($1::int[]) AS pid", [pids])

        receive do
        after
          100 -> end_sessions(application_name, attempts - 1)
        end
    end
  end

  @doc """
  The table that is in a database while a restore has emptied it and not filled it yet.
  """
  @spec restore_marker() :: String.t()
  def restore_marker, do: "homelab_restore_unfinished"

  @doc "Whether a restore emptied the database and did not fill it."
  @spec restore_unfinished?() :: boolean()
  def restore_unfinished?, do: restore_marker() in tables()

  @doc """
  Calls `fun` with the Repo on a connection of its own, for reading a database that was
  just restored: one that was open before has the tables and the extension that were there
  in its caches, and fails on the new ones.
  """
  @spec on_new_connection((-> result)) :: result when result: term()
  def on_new_connection(fun) do
    {:ok, pid} = Repo.start_link(name: nil, pool_size: 1, log: false)
    previous = Repo.put_dynamic_repo(pid)

    try do
      fun.()
    after
      Repo.put_dynamic_repo(previous)
      Supervisor.stop(pid)
    end
  end

  @doc "The migrations this database has run."
  @spec migrations() :: [integer()]
  def migrations, do: Repo |> Ecto.Migrator.migrated_versions() |> Enum.sort()
end
