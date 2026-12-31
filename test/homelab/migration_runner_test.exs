defmodule Homelab.MigrationRunnerTest do
  # Each test calls `start_link/1` the way the supervisor does at boot. The database is
  # broken inside the test's sandbox transaction, so the breakage is rolled back with it.
  use Homelab.DataCase, async: false

  import Mox

  alias Homelab.Config
  alias Homelab.Deployments.PermanentHome
  alias Homelab.MigrationRunner
  alias Homelab.Settings

  setup :verify_on_exit!

  describe "loading the saved settings" do
    # `managed_root` is read from the settings cache only, never from the database.
    test "a saved setting read from the cache only is the saved one after a restart" do
      {:ok, _} = Settings.set("managed_root", "/srv/managed")
      # A restarted node starts with an empty cache.
      Settings.reset_cache()

      assert MigrationRunner.start_link([]) == :ignore
      assert PermanentHome.fetch_managed_root() == {:ok, "/srv/managed"}
    end

    test "settings that cannot be loaded stop the boot, saying what failed and why" do
      {:ok, _} = Settings.set("managed_root", "/srv/managed")
      Settings.reset_cache()
      hide_tables()

      # Migrating here would build the whole schema in the hidden one; this test is
      # about the settings load that follows.
      error =
        assert_raise RuntimeError, fn ->
          MigrationRunner.start_link(migrate: &Homelab.Bootstrap.maybe_seed_from_env/0)
        end

      assert error.message =~ "Could not load the saved Settings"
      assert error.message =~ ~s(relation "system_settings" does not exist)
      assert error.message =~ "defaults instead of the saved values"
    end
  end

  describe "recording the orchestrator" do
    setup do
      original = Application.get_env(:homelab, :orchestrator)
      # Nothing pins one, as in production (config/config.exs).
      Application.put_env(:homelab, :orchestrator, nil)
      Process.put(:docker_client, Homelab.Mocks.DockerClient)
      Config.reset_inferred_orchestrator()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

        "/containers/json?" <> _query, _opts ->
          {:ok, []}
      end)

      on_exit(fn ->
        Application.put_env(:homelab, :orchestrator, original)
        Config.reset_inferred_orchestrator()
      end)

      :ok
    end

    test "records the orchestrator the daemon runs when none is recorded" do
      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_swarm"
    end

    test "leaves a recorded orchestrator as it is" do
      {:ok, _} = Settings.set("orchestrator", "docker_engine")

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_engine"
    end

    test "an orchestrator that cannot be recorded stops the boot, saying what failed and why" do
      refuse_setting("orchestrator")

      error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

      assert error.message =~ "Could not record which orchestrator this host runs"
      assert error.message =~ "orchestrator refused"
    end
  end

  # As in a database that was never migrated: the app's tables are not on the search path.
  defp hide_tables do
    Repo.query!("CREATE SCHEMA unmigrated")
    Repo.query!("SET LOCAL search_path TO unmigrated")
  end

  defp refuse_setting(key) do
    Repo.query!("""
    CREATE FUNCTION refuse_setting() RETURNS trigger AS $$
    BEGIN
      IF NEW.key = '#{key}' THEN
        RAISE EXCEPTION '#{key} refused';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_setting BEFORE INSERT OR UPDATE ON system_settings
    FOR EACH ROW EXECUTE FUNCTION refuse_setting()
    """)
  end
end
