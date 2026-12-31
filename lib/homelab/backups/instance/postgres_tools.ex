defmodule Homelab.Backups.Instance.PostgresTools do
  @moduledoc """
  `pg_dump`, `pg_restore` and `psql`, run in a helper container
  (`Homelab.Docker.HelperContainer`) against HIAB's own database.

  The container is the stock Postgres image of a given major version, because an older
  `pg_dump` refuses a newer server. It shares the network of HIAB's own container, so it
  reaches the database by the name HIAB does; outside a container it is on the host's.

  The connection is as strict as the Repo's. `ssl: true` there means the server's
  certificate is verified against the system's authorities and its name checked, so the
  container is given those authorities and told `verify-full`. The password is in a
  `pgpass` file, never in the environment or a command line, where the daemon would show
  it to anyone who can list containers.
  """

  alias Homelab.Backups.Instance.Database
  alias Homelab.Backups.ReadError
  alias Homelab.Backups.TarIndex
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Infrastructure
  alias Homelab.SelfContainer

  @dir "/hiab"
  @dump "database.dump"
  @restore "restore.sql"

  # A hypertable's rows are in chunks of their own, which excluding the table does not
  # name. A server without TimescaleDB has none, and pg_dump accepts a pattern that
  # matches nothing.
  @without_metrics [
    "--exclude-table-data=public.metric_samples",
    "--exclude-table-data='_timescaledb_internal._hyper_*'"
  ]

  @doc "The image that has the client programs for a server of `major`."
  def image(major), do: "postgres:#{major}-alpine"

  @doc "What the sessions of a container made for `purpose` call themselves at the server."
  def application_name(purpose), do: "homelab-" <> purpose

  @doc """
  Creates the container, ready for `dump/1` or `load/2`. `purpose` and the database are in
  its labels, for `remove_left/1`.
  """
  @spec create(Database.connection(), pos_integer(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def create(connection, major, purpose) do
    image = image(major)

    with {:ok, network} <- network(),
         :ok <- ensure_image(image),
         {:ok, id} <- create_container(connection, image, network, purpose) do
      case HelperContainer.put_files(id, connection_files(connection)) do
        :ok ->
          {:ok, id}

        {:error, reason} ->
          _ = HelperContainer.remove(id)
          {:error, {:postgres_tools_unavailable, reason}}
      end
    end
  end

  defp network do
    if Infrastructure.containerized?() do
      case SelfContainer.id() do
        nil -> {:error, :own_container_unknown}
        id -> {:ok, "container:" <> id}
      end
    else
      {:ok, "host"}
    end
  end

  defp ensure_image(image) do
    with {:error, reason} <- HelperContainer.ensure_image(image),
         do: {:error, {:postgres_image_unavailable, image, reason}}
  end

  defp create_container(connection, image, network, purpose) do
    body = %{
      "Image" => image,
      "Entrypoint" => ["/bin/sh", "/hiab-step.sh"],
      "Cmd" => [],
      "Tty" => true,
      "Env" => ["PGAPPNAME=#{application_name(purpose)}" | env(connection)],
      "Labels" => labels(connection, purpose),
      "HostConfig" => %{
        "NetworkMode" => network,
        "LogConfig" => %{"Type" => "json-file", "Config" => %{}}
      }
    }

    with {:error, reason} <- HelperContainer.create_from(body),
         do: {:error, {:postgres_tools_unavailable, reason}}
  end

  # Another HIAB can use the same daemon, with a database of its own.
  defp labels(%{host: host, port: port, database: database}, purpose),
    do: %{
      "homelab.helper" => purpose,
      "homelab.helper.database" => "#{host}:#{port}/#{database}"
    }

  defp env(connection) do
    tls =
      if connection.tls?,
        do: ["PGSSLMODE=verify-full", "PGSSLROOTCERT=#{@dir}/authorities.pem"],
        else: ["PGSSLMODE=disable"]

    [
      "PGHOST=#{connection.host}",
      "PGPORT=#{connection.port}",
      "PGUSER=#{connection.user}",
      "PGDATABASE=#{connection.database}",
      "PGPASSFILE=#{@dir}/pgpass",
      "PGCONNECT_TIMEOUT=15"
    ] ++ tls
  end

  defp connection_files(connection) do
    pgpass = {in_dir("pgpass"), "*:*:*:*:#{escape(connection.password)}\n"}
    if connection.tls?, do: [pgpass, {in_dir("authorities.pem"), authorities()}], else: [pgpass]
  end

  # In a pgpass line a colon separates fields, and a backslash escapes.
  defp escape(password), do: String.replace(password, ["\\", ":"], &("\\" <> &1))

  # The certificates Erlang verifies the Repo's own connection with.
  defp authorities do
    :public_key.pem_encode(
      for {:cert, der, _decoded} <- :public_key.cacerts_get(),
          do: {:Certificate, der, :not_encrypted}
    )
  end

  @doc "Dumps the database to a file in the container, leaving out the metric samples."
  @spec dump(String.t()) :: :ok | {:error, term()}
  def dump(id) do
    script = """
    set -eu
    chmod 600 #{@dir}/pgpass
    pg_dump --format=custom --compress=0 --no-password #{Enum.join(@without_metrics, " ")} \\
      --file=#{@dir}/#{@dump}
    """

    with {:error, reason} <- run(id, script), do: {:error, {:dump_failed, reason}}
  end

  @doc "The dump as the tar the daemon makes of it, for `Homelab.Backups.Archive.create/5`."
  def source(id) do
    fn acc, fun ->
      path = "/containers/#{id}/archive?path=#{@dir}/#{@dump}"

      with {:ok, {tar, acc}} <-
             Client.get_stream(path, {TarIndex.new(), acc}, &checked(&1, &2, fun)),
           {:ok, _whole} <- TarIndex.finish(tar) do
        {:ok, acc}
      else
        {:error, reason} when reason in [:tar_incomplete, :tar_malformed] ->
          {:error, {:dump_unreadable, reason}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp checked(chunk, {tar, acc}, fun) do
    with {:ok, tar} <- TarIndex.feed(tar, chunk), {:cont, acc} <- fun.(chunk, acc) do
      {:cont, {tar, acc}}
    else
      {:error, reason} -> {:halt, reason}
      {:halt, reason} -> {:halt, reason}
    end
  end

  @doc """
  Puts a dump, given as the tar `source/1` read it as, in the container and has
  `pg_restore` turn it into SQL for `restore/3`. Reads the whole dump and changes nothing.
  """
  @spec load(String.t(), Enumerable.t()) :: :ok | {:error, term()}
  def load(id, tar) do
    # Everything is made anew by the user HIAB connects as, whoever owned it before.
    script = """
    set -eu
    pg_restore --no-owner --no-privileges --no-comments \\
      --file=#{@dir}/#{@restore} #{@dir}/#{@dump}
    rm #{@dir}/#{@dump}
    """

    with :ok <- put_dump(id, tar),
         {:error, reason} <- run(id, script),
         do: {:error, {:dump_not_restorable, reason}}
  end

  defp put_dump(id, tar) do
    with {:error, reason} <- Client.put_stream("/containers/#{id}/archive?path=#{@dir}", tar),
         do: {:error, {:postgres_tools_unavailable, reason}}
  rescue
    error in ReadError -> {:error, error.reason}
  end

  @doc """
  Empties the database of `tables`. With `timescaledb`, the version the dump needs, the
  extension is made anew too: its catalog has rows about the tables that were here.

  Dropping the extension drops the rows of every table that uses it, in any schema. So the
  same transaction first looks whether the database has anything else in it, and changes
  nothing when it has: `{:database_not_hiabs, others}`.

  It also puts `Homelab.Backups.Instance.Database.restore_marker/0` in the database, which
  `restore/3` takes out.
  """
  @spec clear(String.t(), [String.t()], String.t() | nil) :: :ok | {:error, term()}
  def clear(id, tables, timescaledb) do
    drop = [
      only(tables),
      for(table <- tables, do: "DROP TABLE public.#{quoted(table)} CASCADE;\n"),
      if(timescaledb, do: "DROP EXTENSION IF EXISTS timescaledb CASCADE;\n", else: ""),
      "CREATE TABLE #{marker()} (emptied_at timestamptz NOT NULL DEFAULT now());\n"
    ]

    case psql(id, [{"clear.sql", drop}], ["clear.sql"]) do
      {:ok, _output} -> create_extension(id, timescaledb)
      {:error, reason} -> {:error, not_cleared(reason)}
    end
  end

  defp create_extension(_id, nil), do: :ok

  # A session that has had one version of the extension cannot create another.
  defp create_extension(id, version) do
    create = "CREATE EXTENSION timescaledb VERSION '#{version}';\n"
    with {:ok, _output} <- psql(id, [{"extension.sql", create}], ["extension.sql"]), do: :ok
  end

  defp marker, do: "public.#{Database.restore_marker()}"

  @others "others="

  defp only(tables) do
    """
    DO $others$
    DECLARE others jsonb;
    BEGIN
      SELECT jsonb_agg(o.name) INTO others FROM (
        #{Database.others_query(tables)} LIMIT 10
      ) o;
      IF others IS NOT NULL THEN RAISE EXCEPTION '#{@others}%', others; END IF;
    END
    $others$;
    """
  end

  defp not_cleared({:database_not_restored, {:helper_failed, _status, output} = reason}) do
    case Regex.run(~r/#{@others}(\[.*\])/, output) do
      [_, others] -> {:database_not_hiabs, Jason.decode!(others)}
      nil -> {:database_not_emptied, reason}
    end
  end

  defp not_cleared(reason), do: reason

  defp quoted(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  @doc """
  Runs the SQL `load/2` made and then `after_sql`, as one transaction, in a database
  `clear/3` emptied: either both are in the database afterwards, or neither. Returns what
  `after_sql` printed: nothing, unless it says `\\o` first, because what the dump's own
  statements return is discarded.
  """
  @spec restore(String.t(), String.t() | nil, String.t()) :: {:ok, String.t()} | {:error, term()}
  def restore(id, timescaledb, after_sql) do
    before = if timescaledb, do: "SELECT timescaledb_pre_restore();\n", else: ""
    finish = if timescaledb, do: "SELECT timescaledb_post_restore();\n", else: ""

    # The dump's SQL empties the search path, and these name nothing by its schema.
    after_sql = "RESET search_path;\n#{finish}#{after_sql}DROP TABLE #{marker()};\n"
    files = [{"before.sql", before}, {"after.sql", after_sql}]
    psql(id, files, ["before.sql", @restore, "after.sql"])
  end

  # Each call is one session and one transaction.
  defp psql(id, files, order) do
    files = for {name, sql} <- files, do: {in_dir(name), IO.iodata_to_binary(sql)}

    script = """
    set -eu
    chmod 600 #{@dir}/pgpass
    psql --no-psqlrc --quiet --no-password --set=ON_ERROR_STOP=1 --single-transaction \\
      --tuples-only --no-align --output=/dev/null \\
      #{Enum.map_join(order, " ", &"--file=#{@dir}/#{&1}")}
    """

    with :ok <- HelperContainer.put_files(id, files),
         {:ok, output} <- HelperContainer.run(id, script) do
      {:ok, output}
    else
      {:error, reason} -> {:error, {:database_not_restored, reason}}
    end
  end

  @doc """
  Removes the containers `create/3` made for `purpose` and this database that are still
  there, running or not.
  """
  @spec remove_left(String.t()) :: :ok | {:error, term()}
  def remove_left(purpose) do
    labels = for {name, value} <- labels(Database.connection(), purpose), do: "#{name}=#{value}"
    filters = Jason.encode!(%{"label" => labels})

    case Client.get("/containers/json?all=true&filters=#{URI.encode_www_form(filters)}") do
      {:ok, left} ->
        left |> Enum.map(&HelperContainer.remove(&1["Id"])) |> Enum.find(:ok, &(&1 != :ok))

      {:error, reason} ->
        {:error, {:postgres_tools_unavailable, reason}}
    end
  end

  defp run(id, script) do
    with {:ok, _output} <- HelperContainer.run(id, script), do: :ok
  end

  defp in_dir(name), do: String.trim_leading("#{@dir}/#{name}", "/")
end
