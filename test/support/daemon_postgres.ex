defmodule Homelab.DaemonPostgres do
  @moduledoc """
  Real Postgres servers on the throwaway daemon of `Homelab.SwarmTestDaemon`, for
  `:integration` tests of HIAB's own backup.

  A server is on the daemon host's network, at a port of its own. A helper container on
  that network reaches it by the same address the test does, which is the daemon
  container's own.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Repo
  alias Homelab.SwarmTestDaemon

  @timescaledb "timescale/timescaledb:2.17.2-pg17"

  # A colon and a backslash are what a pgpass file escapes, and a quote and a space what a
  # shell or a connection string would trip on.
  @password "it's a:p\\ass $word"

  def timescaledb, do: @timescaledb

  @doc """
  Starts a server of `image`, with a database `hiab`, and returns how the Repo is
  configured for it. The user is a superuser, as the image makes it.

    * `:tls` - `{certificate, key}`, as PEM, to serve and to insist on
  """
  def start!(image, opts \\ []) do
    SwarmTestDaemon.pull!(image)
    port = Enum.random(20_000..29_999)
    files = tls_files(opts[:tls])

    id =
      SwarmTestDaemon.create_container!("hiabtest-pg-#{System.unique_integer([:positive])}", %{
        "Image" => image,
        "Env" => ["POSTGRES_USER=hiab", "POSTGRES_PASSWORD=#{@password}", "POSTGRES_DB=hiab"],
        "Entrypoint" => ["/bin/sh", "-c", start_script(files != [])],
        "Cmd" => ["sh", "postgres", "-p", "#{port}"] ++ settings(image, files != []),
        "HostConfig" => %{"NetworkMode" => "host"}
      })

    if files != [], do: :ok = HelperContainer.put_files(id, files)
    assert {:ok, _} = Client.post("/containers/#{id}/start")

    config = [
      hostname: host!(),
      port: port,
      username: "hiab",
      password: @password,
      database: "hiab"
    ]

    await!(id, port)
    config
  end

  # The key has to be the server's own, and no one else's to read.
  defp start_script(true) do
    "cp /tls.* /tmp/ && chown postgres /tmp/tls.* && chmod 600 /tmp/tls.* && " <>
      start_script(false)
  end

  defp start_script(false), do: ~s(exec docker-entrypoint.sh "$@")

  defp settings(image, tls?) do
    library =
      if image =~ "timescale", do: ["-c", "shared_preload_libraries=timescaledb"], else: []

    tls =
      if tls?,
        do: ~w(-c ssl=on -c ssl_cert_file=/tmp/tls.crt -c ssl_key_file=/tmp/tls.key),
        else: []

    library ++ tls
  end

  defp tls_files(nil), do: []
  defp tls_files({certificate, key}), do: [{"tls.crt", certificate}, {"tls.key", key}]

  # The address the daemon's host has on the network this machine reaches it by.
  defp host! do
    SwarmTestDaemon.pull!(HelperContainer.image())

    assert {:ok, id} =
             HelperContainer.create_from(%{
               "Image" => HelperContainer.image(),
               "Cmd" => ["hostname", "-i"],
               "Tty" => true,
               "HostConfig" => %{"NetworkMode" => "host"}
             })

    assert :ok = HelperContainer.start(id)
    assert {:ok, 0} = HelperContainer.wait(id)
    assert {:ok, output} = HelperContainer.logs(id)
    :ok = HelperContainer.remove(id)
    output |> String.split() |> hd()
  end

  # The image starts a server of its own to set the database up, on a socket only.
  defp await!(id, port, attempts \\ 120)

  defp await!(id, _port, 0) do
    {:ok, log} = HelperContainer.logs(id)
    flunk("Postgres never answered:\n#{log}")
  end

  defp await!(id, port, attempts) do
    case exec(id, ["pg_isready", "-h", "127.0.0.1", "-p", "#{port}"]) do
      {0, _output} ->
        :ok

      _not_yet ->
        receive do
        after
          500 -> await!(id, port, attempts - 1)
        end
    end
  end

  # A container that is not running yet, or not any more, refuses the command.
  defp exec(id, command) do
    body = %{"Cmd" => command, "AttachStdout" => true, "Tty" => true}

    with {:ok, %{"Id" => exec}} <- Client.post("/containers/#{id}/exec", body),
         {:ok, output} <- Client.post("/exec/#{exec}/start", %{"Tty" => true, "Detach" => false}),
         {:ok, %{"ExitCode" => status}} <- Client.get("/exec/#{exec}/json") do
      {status, output}
    end
  end

  @doc "Stops a server `start!/2` started."
  def stop!(config) do
    assert {:ok, containers} = Client.get("/containers/json")
    port = "-p #{config[:port]}"
    assert [%{"Id" => id}] = Enum.filter(containers, &String.contains?(&1["Command"], port))
    assert {:ok, _} = Client.post("/containers/#{id}/stop")
  end

  @doc "Runs statements on a server, each on its own."
  def query!(config, statements) do
    {:ok, pid} = Postgrex.start_link(Keyword.put(config, :pool_size, 1))
    for statement <- List.wrap(statements), do: Postgrex.query!(pid, statement, [])
    GenServer.stop(pid)
    :ok
  end

  @doc """
  Makes `config` HIAB's database for the test: what the Repo is configured with, and what
  this process's queries go to.
  """
  def use!(config) do
    previous = Application.fetch_env!(:homelab, Repo)
    config = Keyword.merge([pool_size: 2, log: false], config)
    Application.put_env(:homelab, Repo, config)

    pid = start_supervised!({Repo, Keyword.put(config, :name, nil)}, id: make_ref())
    default = Repo.put_dynamic_repo(pid)

    on_exit(fn -> Application.put_env(:homelab, Repo, previous) end)
    %{pid: pid, default: default}
  end

  @doc """
  Does to a database what HIAB does at its first start, without making it HIAB's. `opts`
  are `migrate!/2`'s.
  """
  def first_start!(config, opts \\ []) do
    {:ok, pid} = Repo.start_link(Keyword.merge(config, name: nil, pool_size: 2, log: false))
    migrate!(%{pid: pid}, opts)
    Supervisor.stop(pid)
  end

  @doc """
  Runs HIAB's migrations on the database `use!/1` made its own.

    * `:except` - versions to leave out, for the database of a HIAB that did not have them
  """
  def migrate!(%{pid: pid}, opts \\ []) do
    path = migrations(opts[:except])

    # The migrator compiles the migrations each time it runs, and warns that they were
    # already compiled.
    warns? = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      Ecto.Migrator.run(Repo, path, :up, all: true, dynamic_repo: pid, log: false)
    after
      Code.put_compiler_option(:ignore_module_conflict, warns?)
    end
  end

  defp migrations(nil), do: Ecto.Migrator.migrations_path(Repo)

  defp migrations(except) do
    dir =
      Path.join(System.tmp_dir!(), "hiabtest-migrations-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    for path <- Path.wildcard(Path.join(migrations(nil), "*.exs")),
        {version, _name} = path |> Path.basename() |> Integer.parse(),
        version not in except,
        do: File.cp!(path, Path.join(dir, Path.basename(path)))

    dir
  end
end
