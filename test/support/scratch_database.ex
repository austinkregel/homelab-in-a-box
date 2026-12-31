defmodule Homelab.ScratchDatabase do
  @moduledoc """
  Empty databases with a real connection pool, for tests that migrate.

  `Ecto.Migrator` holds one connection and runs each migration in a task that needs
  another, which a sandbox pool of one never gives it. So the repo runs as a dynamic
  instance on a database that is created for the test and dropped after.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  @doc "Makes the calling test use `repo` on an empty database until it ends."
  def start!(repo) do
    name = "hiab_scratch_#{System.unique_integer([:positive])}_#{System.os_time()}"
    admin_query!(repo, "CREATE DATABASE #{name}")
    on_exit(fn -> admin_query!(repo, "DROP DATABASE IF EXISTS #{name} WITH (FORCE)") end)

    instance = Module.concat(repo, Scratch)

    config =
      repo
      |> connection()
      |> Keyword.merge(name: instance, database: name, pool_size: 3, log: false)

    start_supervised!(Supervisor.child_spec({repo, config}, id: instance))
    repo.put_dynamic_repo(instance)
    :ok
  end

  # The databases are made through a connection to the repo's server, as the same user, which
  # must be allowed to create databases.
  defp admin_query!(repo, sql) do
    {:ok, conn} = Postgrex.start_link(connection(repo) ++ [database: "postgres"])
    Postgrex.query!(conn, sql, [])
    GenServer.stop(conn)
  end

  defp connection(repo) do
    :homelab
    |> Application.fetch_env!(repo)
    |> Keyword.take([:username, :password, :hostname, :port])
  end
end
