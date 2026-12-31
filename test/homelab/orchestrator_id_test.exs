defmodule Homelab.OrchestratorIdTest do
  @moduledoc """
  An orchestrator id that names no driver is refused where it enters and is an error
  wherever it is read: never stored, and never resolved by asking the daemon instead.
  """
  use Homelab.DataCase, async: false

  import Mox

  alias Homelab.Config
  alias Homelab.MigrationRunner
  alias Homelab.Settings

  setup :verify_on_exit!

  setup do
    original = Application.get_env(:homelab, :orchestrator)
    # Nothing pins one, as in production (config/config.exs).
    Application.put_env(:homelab, :orchestrator, nil)
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Settings.reset_cache()
    Config.reset_inferred_orchestrator()

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, original)
      Config.reset_inferred_orchestrator()
      Settings.reset_cache()
      System.delete_env("HOMELAB_SEED_SETUP")
      System.delete_env("HOMELAB_ORCHESTRATOR")
    end)

    :ok
  end

  defp swarm_manager do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

      "/containers/json?" <> _query, _opts ->
        {:ok, []}
    end)
  end

  defp valid_ids, do: Enum.map(Config.orchestrators(), & &1.driver_id())

  describe "Config.orchestrator_by_id/1" do
    test "finds each driver by its own id" do
      for module <- Config.orchestrators() do
        assert Config.orchestrator_by_id(module.driver_id()) == {:ok, module}
      end
    end

    test "an id that names no driver is an error listing the ids there are" do
      assert Config.orchestrator_by_id("docker-swarm") ==
               {:error, {:unknown_orchestrator, "docker-swarm", valid_ids()}}

      assert valid_ids() == ["docker_engine", "docker_swarm"]
    end
  end

  describe "a recorded id that names no driver" do
    test "is an error from Config, not the daemon's answer" do
      swarm_manager()
      {:ok, _} = Settings.set("orchestrator", "docker-swarm")

      assert Config.fetch_orchestrator() ==
               {:error, {:unknown_orchestrator, "docker-swarm", valid_ids()}}

      error = assert_raise RuntimeError, fn -> Config.orchestrator() end
      assert error.message =~ ~s("docker-swarm")
      assert error.message =~ "docker_engine, docker_swarm"
    end

    test "stops the boot, says how to correct it, and leaves the record alone" do
      swarm_manager()
      {:ok, _} = Settings.set("orchestrator", "docker-swarm")

      error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

      assert error.message =~ ~s(The recorded orchestrator "docker-swarm" names no driver)
      assert error.message =~ "docker_engine, docker_swarm"
      assert error.message =~ "HOMELAB_ORCHESTRATOR"
      assert Settings.get("orchestrator") == "docker-swarm"
    end

    test "is replaced by a set HOMELAB_ORCHESTRATOR, after setup is finished" do
      swarm_manager()
      {:ok, _} = Settings.mark_setup_completed()
      {:ok, _} = Settings.set("orchestrator", "docker-swarm")
      System.put_env("HOMELAB_ORCHESTRATOR", "docker_engine")

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_engine"
    end

    test "is not replaced by a HOMELAB_ORCHESTRATOR that names no driver either" do
      swarm_manager()
      {:ok, _} = Settings.mark_setup_completed()
      {:ok, _} = Settings.set("orchestrator", "docker-swarm")
      System.put_env("HOMELAB_ORCHESTRATOR", "swarm")

      error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

      assert error.message =~ ~s(HOMELAB_ORCHESTRATOR is "swarm")
      assert error.message =~ "docker_engine, docker_swarm"
      assert Settings.get("orchestrator") == "docker-swarm"
    end
  end

  describe "a recorded id that names a driver" do
    test "is not changed by HOMELAB_ORCHESTRATOR once setup is finished" do
      swarm_manager()
      {:ok, _} = Settings.mark_setup_completed()
      {:ok, _} = Settings.set("orchestrator", "docker_swarm")
      System.put_env("HOMELAB_SEED_SETUP", "true")
      System.put_env("HOMELAB_ORCHESTRATOR", "docker_engine")

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_swarm"
    end
  end

  describe "HOMELAB_ORCHESTRATOR while setup is unfinished" do
    setup do
      System.put_env("HOMELAB_SEED_SETUP", "true")
      :ok
    end

    test "naming no driver, it stops the boot with the valid ids and is not recorded" do
      swarm_manager()
      System.put_env("HOMELAB_ORCHESTRATOR", "docker-swarm")

      error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

      assert error.message =~ ~s(HOMELAB_ORCHESTRATOR is "docker-swarm")
      assert error.message =~ "docker_engine, docker_swarm"
      assert Settings.get("orchestrator") == nil
    end

    test "naming a driver, it is recorded" do
      swarm_manager()
      System.put_env("HOMELAB_ORCHESTRATOR", "docker_engine")

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_engine"
    end
  end
end
