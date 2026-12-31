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

  @type server :: %{
          major: pos_integer(),
          size_bytes: non_neg_integer(),
          timescaledb: String.t() | nil,
          superuser?: boolean()
        }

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
           pg_database_size(current_database()),
           (SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'),
           (SELECT rolsuper FROM pg_roles WHERE rolname = current_user)
    """

    case Repo.query(query) do
      {:ok, %{rows: [[major, size_bytes, timescaledb, superuser?]]}} ->
        {:ok,
         %{
           major: major,
           size_bytes: size_bytes,
           timescaledb: timescaledb,
           superuser?: superuser?
         }}

      {:error, reason} ->
        {:error, {:database_unanswered, Exception.message(reason)}}
    end
  end

  @doc "The versions of TimescaleDB the server can make in this database."
  @spec timescaledb_versions() :: [String.t()]
  def timescaledb_versions do
    names("SELECT version::text FROM pg_available_extension_versions WHERE name = 'timescaledb'")
  end

  @doc "The tables of the database's `public` schema."
  @spec tables() :: [String.t()]
  def tables,
    do: names("SELECT tablename::text FROM pg_tables WHERE schemaname = 'public' ORDER BY 1")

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
