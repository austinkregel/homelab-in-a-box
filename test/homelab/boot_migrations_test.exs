defmodule Homelab.BootMigrationsTest do
  # A boot migrates both databases, with no flag to turn it on, and a migration that fails
  # stops it. Each test calls `MigrationRunner.start_link/1` the way the supervisor does
  # (no options).
  #
  # See `Homelab.ScratchDatabase` for the databases it migrates.
  use ExUnit.Case, async: false

  alias Homelab.MigrationRunner
  alias Homelab.Mocks.DockerClient
  alias Homelab.ObanRepo
  alias Homelab.Repo
  alias Homelab.ScratchDatabase

  @app_version 20_261_218_011_855
  @app_table "set_aside_containers"

  setup do
    ScratchDatabase.start!(Repo)
    ScratchDatabase.start!(ObanRepo)
    on_exit(fn -> Homelab.Settings.reset_cache() end)

    :ok
  end

  test "a boot migrates empty databases, with no flag set" do
    assert System.get_env("BOOTSTRAP") == nil
    refute table?(Repo, @app_table)
    refute table?(ObanRepo, "oban_jobs")

    assert MigrationRunner.start_link([]) == :ignore

    assert table?(Repo, @app_table)
    assert table?(ObanRepo, "oban_jobs")
    assert applied?(Repo, @app_version)
  end

  test "a boot of migrated databases applies nothing and carries on" do
    assert MigrationRunner.start_link([]) == :ignore
    %{rows: [[before]]} = Repo.query!("SELECT count(*) FROM schema_migrations")

    assert MigrationRunner.start_link([]) == :ignore

    %{rows: [[after_boot]]} = Repo.query!("SELECT count(*) FROM schema_migrations")
    assert after_boot == before
  end

  test "a boot applies a migration the database is missing" do
    assert MigrationRunner.start_link([]) == :ignore
    Repo.query!("DROP TABLE #{@app_table}")
    Repo.query!("DELETE FROM schema_migrations WHERE version = $1", [@app_version])

    assert MigrationRunner.start_link([]) == :ignore

    assert table?(Repo, @app_table)
    assert applied?(Repo, @app_version)
  end

  test "a migration that fails stops the boot, naming the repo and the failure" do
    assert MigrationRunner.start_link([]) == :ignore
    # Its row is gone but its table is not, as in a database restored from a mismatched
    # backup: the migration runs again and cannot create what exists.
    Repo.query!("DELETE FROM schema_migrations WHERE version = $1", [@app_version])

    error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

    assert error.message =~ "Migrating Homelab.Repo failed"
    assert error.message =~ @app_table
    assert error.message =~ "the app stops here"
  end

  # A migration can encrypt what it finds, so with the wrong key none of them may run.
  test "a key that is not the database's stops the boot before a pending migration runs" do
    assert MigrationRunner.start_link([]) == :ignore
    Repo.query!("DROP TABLE #{@app_table}")
    Repo.query!("DELETE FROM schema_migrations WHERE version = $1", [@app_version])

    for key <- ["not-the-database-key", ""] do
      Homelab.TestSecretKey.with_key(key, fn ->
        assert_raise RuntimeError, ~r/secret_key_base/, fn -> MigrationRunner.start_link([]) end
      end)

      refute table?(Repo, @app_table)
      refute applied?(Repo, @app_version)
    end
  end

  test "a blank key stops the boot of an empty database, which stays empty" do
    Homelab.TestSecretKey.with_key("", fn ->
      assert_raise RuntimeError, ~r/secret_key_base/, fn -> MigrationRunner.start_link([]) end
    end)

    refute table?(Repo, "schema_migrations")
  end

  # `Homelab.Backups.Instance.Interrupted`: a restore that was killed after it emptied the
  # database. A boot that went on would make a new, empty HIAB of it.
  test "a database that is only half restored stops the boot, and stays as it is" do
    Repo.query!("CREATE TABLE homelab_restore_unfinished (emptied_at timestamptz)")

    assert_raise RuntimeError, ~r/A restore of HIAB was not finished/, fn ->
      MigrationRunner.start_link([])
    end

    refute table?(Repo, "schema_migrations")
  end

  test "a boot removes the container that read the host's routes when HIAB was killed" do
    Mox.set_mox_global()
    Homelab.StackDaemon.put_env(:docker_client, DockerClient)
    test = self()

    Mox.stub(DockerClient, :get, fn "/containers/json?all=true&filters=" <> filters, _opts ->
      if URI.decode_www_form(filters) =~ "homelab.helper=host-routes",
        do: {:ok, [%{"Id" => "left"}]},
        else: {:ok, []}
    end)

    Mox.stub(DockerClient, :delete, fn path, _opts ->
      send(test, {:deleted, path})
      {:ok, ""}
    end)

    assert MigrationRunner.start_link([]) == :ignore
    assert_received {:deleted, "/containers/left?" <> _}
    refute_received {:deleted, _another}
  end

  test "a boot does not wait for the locks of a restore or a dump that was cut off" do
    assert MigrationRunner.start_link([]) == :ignore

    for name <- ["homelab-instance-restore", "homelab-instance-backup"] do
      backend = hold_locks!(name)
      assert backend in holders()

      assert MigrationRunner.start_link([]) == :ignore
      refute backend in holders()
    end
  end

  defp holders do
    %{rows: rows} =
      Repo.query!("SELECT pid FROM pg_locks WHERE relation = 'schema_migrations'::regclass")

    List.flatten(rows)
  end

  # A session of its own on the test's database, in a transaction that has locked what a
  # restore drops and a dump reads. Returns the server's process.
  defp hold_locks!(application_name) do
    %{rows: [[database]]} = Repo.query!("SELECT current_database()")

    config =
      :homelab
      |> Application.fetch_env!(Repo)
      |> Keyword.take([:username, :password, :hostname, :port])
      |> Keyword.merge(database: database, parameters: [application_name: application_name])

    session = start_supervised!({Postgrex, config}, id: application_name)
    test = self()

    start_supervised!(
      {Task,
       fn ->
         Postgrex.transaction(
           session,
           fn conn ->
             Postgrex.query!(conn, "LOCK TABLE system_settings, schema_migrations", [])
             %{rows: [[backend]]} = Postgrex.query!(conn, "SELECT pg_backend_pid()", [])
             send(test, {:locked, backend})
             Process.sleep(:infinity)
           end,
           timeout: :infinity
         )
       end},
      id: {:holder, application_name}
    )

    assert_receive {:locked, backend}, 5_000
    backend
  end

  defp table?(repo, name) do
    %{rows: [[found]]} = repo.query!("SELECT to_regclass($1) IS NOT NULL", ["public." <> name])
    found
  end

  defp applied?(repo, version) do
    %{rows: [[count]]} =
      repo.query!("SELECT count(*) FROM schema_migrations WHERE version = $1", [version])

    count == 1
  end
end
