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

  @doc "The newest migration this database has run."
  @spec newest_migration() :: integer()
  def newest_migration, do: Repo |> Ecto.Migrator.migrated_versions() |> Enum.max()
end
