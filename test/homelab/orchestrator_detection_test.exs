defmodule Homelab.OrchestratorDetectionTest do
  @moduledoc """
  Which orchestrator the host runs, as the daemon answers it.

  The daemon either answers "manager" or "not a manager", or it cannot be asked. The
  last is never read as "not a manager": nothing is recorded from it, and every caller
  that needs the answer fails with the reason instead of acting on Docker Engine.
  """
  use Homelab.DataCase, async: false

  import Mox

  alias Homelab.Config
  alias Homelab.Docker.Network
  alias Homelab.Infrastructure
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
    end)

    :ok
  end

  defp daemon(:manager),
    do: daemon_info(%{"LocalNodeState" => "active", "ControlAvailable" => true})

  defp daemon(:worker),
    do: daemon_info(%{"LocalNodeState" => "active", "ControlAvailable" => false})

  defp daemon(:inactive),
    do: daemon_info(%{"LocalNodeState" => "inactive", "ControlAvailable" => false})

  defp daemon(:unreachable) do
    stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts ->
      {:error, {:connection_error, :econnrefused}}
    end)
  end

  defp daemon_info(swarm) do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts -> {:ok, %{"Swarm" => swarm}}
      "/containers/json?" <> _query, _opts -> {:ok, []}
    end)
  end

  describe "Network.swarm_manager/0" do
    test "a manager, a worker and a daemon outside a swarm are answers" do
      daemon(:manager)
      assert Network.swarm_manager() == {:ok, true}

      daemon(:worker)
      assert Network.swarm_manager() == {:ok, false}

      daemon(:inactive)
      assert Network.swarm_manager() == {:ok, false}
    end

    test "a daemon that cannot be asked is an error, not \"not a manager\"" do
      daemon(:unreachable)
      assert Network.swarm_manager() == {:error, {:connection_error, :econnrefused}}
    end

    # A locked manager (autolock) has not unlocked its Raft store yet, and a pending node
    # is still joining: neither has said what it will be.
    for state <- ~w(locked pending error) do
      test "a node in the #{state} state has not answered" do
        daemon_info(%{"LocalNodeState" => unquote(state), "ControlAvailable" => false})
        assert Network.swarm_manager() == {:error, {:swarm_state, unquote(state)}}
      end
    end
  end

  describe "recording the orchestrator at boot" do
    test "a daemon that cannot be asked stops the boot and records nothing" do
      daemon(:unreachable)

      error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

      assert error.message =~ "Could not tell which orchestrator this host runs"
      assert error.message =~ ":econnrefused"
      assert Settings.get("orchestrator") == nil
    end

    test "a write the database refuses stops the boot, saying why" do
      daemon(:manager)
      reject_as_duplicate("orchestrator")

      error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

      assert error.message =~ "Could not record which orchestrator this host runs"
      assert error.message =~ "has already been taken"
      assert Settings.get("orchestrator") == nil
    end

    test "a manager is recorded as Docker Swarm, a worker as Docker Engine" do
      daemon(:manager)
      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_swarm"

      Settings.delete("orchestrator")
      daemon(:worker)
      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_engine"
    end
  end

  describe "HOMELAB_ORCHESTRATOR" do
    setup do
      System.put_env("HOMELAB_SEED_SETUP", "true")

      on_exit(fn ->
        System.delete_env("HOMELAB_SEED_SETUP")
        System.delete_env("HOMELAB_ORCHESTRATOR")
      end)

      :ok
    end

    # The Settings control records Docker Engine on a Swarm manager without asking the
    # daemon: it is how an operator leaves Swarm. The variable is the same choice.
    test "set, it is recorded as the operator's choice, whatever the daemon runs" do
      daemon(:manager)
      System.put_env("HOMELAB_ORCHESTRATOR", "docker_engine")

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_engine"
    end

    test "blank, the orchestrator is the one the daemon runs" do
      daemon(:manager)
      System.put_env("HOMELAB_ORCHESTRATOR", "")

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_swarm"
    end
  end

  describe "Config.orchestrator/0 with nothing recorded" do
    test "a daemon that cannot be asked raises, and the next answer is not a memo of it" do
      daemon(:unreachable)

      error = assert_raise RuntimeError, fn -> Config.orchestrator() end
      assert error.message =~ "No orchestrator is recorded"
      assert error.message =~ ":econnrefused"
      assert Config.fetch_orchestrator() == {:error, {:connection_error, :econnrefused}}

      daemon(:manager)
      assert Config.orchestrator() == Homelab.Orchestrators.DockerSwarm
    end
  end

  describe "networks on a daemon that cannot be asked" do
    test "an existing overlay is not torn down and recreated as a bridge" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts ->
          {:error, {:connection_error, :timeout}}

        "/networks/app_net", _opts ->
          {:ok, %{"Name" => "app_net", "Driver" => "overlay", "Containers" => %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        flunk("removed #{path} on a daemon that did not say what it is")
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        flunk("created #{path} on a daemon that did not say what it is")
      end)

      assert Network.ensure_for_workload("app_net") == {:error, {:connection_error, :timeout}}
    end

    test "a missing network is not created as a bridge" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts -> {:error, {:connection_error, :timeout}}
        "/networks/app_net", _opts -> {:error, {:not_found, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        flunk("created #{path} on a daemon that did not say what it is")
      end)

      assert Network.ensure("app_net") == {:error, {:connection_error, :timeout}}
      assert Network.ensure_for_workload("app_net") == {:error, {:connection_error, :timeout}}
    end
  end

  describe "Traefik on a daemon that cannot be asked" do
    setup do
      prev = System.get_env("TRAEFIK_DNS_API_TOKEN")
      System.put_env("TRAEFIK_DNS_API_TOKEN", "cf-token-xyz")

      on_exit(fn ->
        if prev,
          do: System.put_env("TRAEFIK_DNS_API_TOKEN", prev),
          else: System.delete_env("TRAEFIK_DNS_API_TOKEN")
      end)

      :ok
    end

    test "is not created without the Swarm provider" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _opts -> {:error, {:connection_error, :timeout}}
        _path, _opts -> {:error, {:not_found, %{}}}
      end)

      stub(Homelab.Mocks.DockerClient, :upload_archive, fn _name, _path, _tar -> :ok end)
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
        flunk("posted #{path} on a daemon that did not say whether it runs Swarm")
      end)

      assert Infrastructure.ensure_traefik() == {:error, {:connection_error, :timeout}}
    end
  end

  # As a concurrent insert of the same key would: Postgres reports the unique index, and
  # Ecto hands the write back as an invalid changeset rather than raising.
  defp reject_as_duplicate(key) do
    Repo.query!("""
    CREATE FUNCTION reject_as_duplicate() RETURNS trigger AS $$
    BEGIN
      IF NEW.key = '#{key}' THEN
        RAISE EXCEPTION USING ERRCODE = 'unique_violation',
          CONSTRAINT = 'system_settings_key_index',
          MESSAGE = 'duplicate key value violates unique constraint "system_settings_key_index"';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER reject_as_duplicate BEFORE INSERT OR UPDATE ON system_settings
    FOR EACH ROW EXECUTE FUNCTION reject_as_duplicate()
    """)
  end
end
