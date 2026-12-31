defmodule Homelab.BootMigrationsTest do
  # A boot migrates both databases, with no flag to turn it on, and a migration that fails
  # stops it. Each test calls `MigrationRunner.start_link/1` the way the supervisor does
  # (no options).
  #
  # See `Homelab.ScratchDatabase` for the databases it migrates.
  use ExUnit.Case, async: false

  alias Homelab.MigrationRunner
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
