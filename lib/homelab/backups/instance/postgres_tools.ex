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

  # The rows of a table that TimescaleDB splits are in tables of its own, which are not
  # among HIAB's.
  @metrics "metric_samples"

  @doc "The image that has the client programs for a server of `major`."
  def image(major), do: "postgres:#{major}-alpine"

  @doc "What the sessions of a container made for `purpose` call themselves at the server."
  def application_name(purpose), do: "homelab-" <> purpose

  @doc """
  Creates the container, ready for `dump/2` or `load/2`. `purpose` and the database are in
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

  @doc """
  Dumps `tables` to a file in the container, without the metric samples. Nothing else that
  is in the database goes with them, so no extension has to be there to restore it.
  """
  @spec dump(String.t(), [String.t()]) :: :ok | {:error, term()}
  def dump(id, tables) do
    script = """
    set -eu
    chmod 600 #{@dir}/pgpass
    pg_dump --format=custom --compress=0 --no-password --strict-names \\
      #{Enum.map_join(tables, " ", &"--table='public.#{quoted(&1)}'")} \\
      --exclude-table-data=public.#{@metrics} \\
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
  `pg_restore` turn it into SQL for `rehearse/4` and `restore/3`. Reads the whole dump and
  changes nothing.
  """
  @spec load(String.t(), Enumerable.t()) :: :ok | {:error, term()}
  def load(id, tar) do
    # Everything is made anew by the user HIAB connects as, whoever owned it before. A table
    # that TimescaleDB splits has a trigger of the extension's. It is left out, and
    # `restore/3` has the extension that is here split the table again.
    script = """
    set -eu
    pg_restore --list #{@dir}/#{@dump} > #{@dir}/contents
    sed -i '/ TRIGGER public #{@metrics} ts_insert_blocker /d' #{@dir}/contents
    pg_restore --use-list=#{@dir}/contents --no-owner --no-privileges --no-comments \\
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
  Does all that `clear/2` and `restore/3` do, as one transaction that is rolled back. So
  whatever this server or this user cannot do is found out with nothing changed.
  """
  @spec rehearse(String.t(), [String.t()], Database.timescaledb(), String.t()) ::
          :ok | {:error, term()}
  def rehearse(id, tables, timescaledb, after_sql) do
    files = [
      {"begin.sql", "BEGIN;\n"},
      {"clear.sql", clearing(tables)},
      {"after.sql", restoring(timescaledb, after_sql)},
      {"rollback.sql", "ROLLBACK;\n"}
    ]

    case psql(id, files, ["begin.sql", "clear.sql", @restore, "after.sql", "rollback.sql"], "") do
      {:ok, _output} -> :ok
      {:error, reason} -> {:error, not_cleared(reason, :restore_would_fail)}
    end
  end

  @doc """
  Empties the database of `tables`. The same transaction first looks whether the database
  has anything else in it, and changes nothing when it has: `{:database_not_hiabs, others}`.

  It also puts `Homelab.Backups.Instance.Database.restore_marker/0` in the database, which
  `restore/3` takes out.
  """
  @spec clear(String.t(), [String.t()]) :: :ok | {:error, term()}
  def clear(id, tables) do
    case transaction(id, [{"clear.sql", clearing(tables)}], ["clear.sql"]) do
      {:ok, _output} -> :ok
      {:error, reason} -> {:error, not_cleared(reason, :database_not_emptied)}
    end
  end

  defp clearing(tables) do
    [
      only(tables),
      for(table <- tables, do: "DROP TABLE public.#{quoted(table)} CASCADE;\n"),
      "CREATE TABLE #{marker()} (emptied_at timestamptz NOT NULL DEFAULT now());\n"
    ]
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

  defp not_cleared({:database_not_restored, {:helper_failed, _status, output} = reason}, failed) do
    case Regex.run(~r/#{@others}(\[.*\])/, output) do
      [_, others] -> {:database_not_hiabs, Jason.decode!(others)}
      nil -> {failed, reason}
    end
  end

  defp not_cleared(reason, _failed), do: reason

  defp quoted(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  @doc """
  Runs the SQL `load/2` made and then `after_sql`, as one transaction, in a database
  `clear/2` emptied: either both are in the database afterwards, or neither. Has TimescaleDB
  split the metric samples by time where it can (`Database.timescaledb/0`). Returns what
  `after_sql` printed: nothing, unless it says `\\o` first, because what the dump's own
  statements return is discarded.
  """
  @spec restore(String.t(), Database.timescaledb(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def restore(id, timescaledb, after_sql) do
    after_sql = restoring(timescaledb, after_sql)
    transaction(id, [{"after.sql", after_sql}], [@restore, "after.sql"])
  end

  # The dump's SQL empties the search path, and these name nothing by its schema.
  defp restoring(timescaledb, after_sql),
    do: "RESET search_path;\n#{split(timescaledb)}#{after_sql}DROP TABLE #{marker()};\n"

  defp split(:none), do: ""
  defp split(:creatable), do: "CREATE EXTENSION timescaledb CASCADE;\n" <> split(:installed)
  defp split(:installed), do: "SELECT create_hypertable('#{@metrics}', 'recorded_at');\n"

  defp transaction(id, files, order), do: psql(id, files, order, "--single-transaction")

  # Each call is one session.
  defp psql(id, files, order, transaction) do
    files = for {name, sql} <- files, do: {in_dir(name), IO.iodata_to_binary(sql)}

    script = """
    set -eu
    chmod 600 #{@dir}/pgpass
    psql --no-psqlrc --quiet --no-password --set=ON_ERROR_STOP=1 #{transaction} \\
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
