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
  alias Homelab.Backups.TarIndex
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Infrastructure
  alias Homelab.SelfContainer

  @dir "/hiab"
  @dump "database.dump"

  # A hypertable's rows are in chunks of their own, which excluding the table does not
  # name. A server without TimescaleDB has none, and pg_dump accepts a pattern that
  # matches nothing.
  @without_metrics [
    "--exclude-table-data=public.metric_samples",
    "--exclude-table-data='_timescaledb_internal._hyper_*'"
  ]

  @doc "The image that has the client programs for a server of `major`."
  def image(major), do: "postgres:#{major}-alpine"

  @doc "Creates the container, ready for `dump/1` or `restore/3`. `purpose` is its label's value."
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
      "Env" => env(connection),
      "Labels" => %{"homelab.helper" => purpose},
      "HostConfig" => %{
        "NetworkMode" => network,
        "LogConfig" => %{"Type" => "json-file", "Config" => %{}}
      }
    }

    with {:error, reason} <- HelperContainer.create_from(body),
         do: {:error, {:postgres_tools_unavailable, reason}}
  end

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

  defp run(id, script) do
    with {:ok, _output} <- HelperContainer.run(id, script), do: :ok
  end

  defp in_dir(name), do: String.trim_leading("#{@dir}/#{name}", "/")
end
