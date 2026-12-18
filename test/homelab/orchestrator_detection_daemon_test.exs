defmodule Homelab.OrchestratorDetectionDaemonTest do
  @moduledoc """
  The first boot of `docker-compose.prod.yml` on a real Swarm manager (`:integration`; see
  `Homelab.SwarmTestDaemon`), and on a daemon that does not answer.

  The compose file is rendered by `docker compose config` with the operator's variables,
  and the environment it gives the app is the one the boot reads here.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration

  alias Homelab.Config
  alias Homelab.Docker.ReqClient
  alias Homelab.MigrationRunner
  alias Homelab.Settings

  @compose Path.expand("../../docker-compose.prod.yml", __DIR__)

  setup do
    original = Application.get_env(:homelab, :orchestrator)
    # Nothing pins one, as in production (config/config.exs).
    Application.put_env(:homelab, :orchestrator, nil)
    Settings.reset_cache()
    Config.reset_inferred_orchestrator()

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, original)
      Config.reset_inferred_orchestrator()
      Settings.reset_cache()
    end)

    :ok
  end

  # The `homelab` service's environment as compose renders it from `operator_env` and
  # nothing else, put into this VM's environment for the boot to read.
  defp boot_env_from_compose!(operator_env) do
    dir = Path.join(System.tmp_dir!(), "hiab-compose-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    File.cp!(@compose, Path.join(dir, "docker-compose.prod.yml"))
    # `env_file: .env` must exist; the operator's values are passed below instead.
    File.write!(Path.join(dir, ".env"), "")

    clean =
      System.get_env()
      |> Map.keys()
      |> Enum.filter(&(String.starts_with?(&1, "HOMELAB_") or String.starts_with?(&1, "PHX_")))
      |> Enum.map(&{&1, nil})

    # Rendering does not need a daemon; if it ever asked one, it would be the test's.
    daemon = [
      {"DOCKER_HOST",
       "tcp://" <> URI.parse(System.fetch_env!("HOMELAB_TEST_DOCKER_URL")).authority}
    ]

    {out, 0} =
      System.cmd(
        "docker",
        ["compose", "-f", "docker-compose.prod.yml", "config", "--format", "json"],
        cd: dir,
        env: clean ++ daemon ++ operator_env,
        stderr_to_stdout: false
      )

    env = Jason.decode!(out)["services"]["homelab"]["environment"]

    seeded =
      env
      |> Enum.filter(fn {key, _} -> String.starts_with?(key, "HOMELAB_") end)

    for {key, value} <- seeded, do: put_env_for_test(key, value || "")

    Map.new(seeded)
  end

  defp put_env_for_test(key, value) do
    previous = System.get_env(key)
    System.put_env(key, value)
    on_exit(fn -> restore_env(key, previous) end)
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)

  # What an operator who followed the readme has in `.env`, with no OIDC issuer yet, so
  # setup stays incomplete and the wizard runs.
  defp operator_env do
    [
      {"HOMELAB_BASE_DOMAIN", "lab.example.com"},
      {"HOMELAB_OIDC_CLIENT_SECRET", "secret"},
      {"PHX_HOST", "lab.example.com"}
    ]
  end

  describe "on a Swarm manager, with HOMELAB_ORCHESTRATOR unset" do
    setup do
      Homelab.SwarmTestDaemon.use!()
      :ok
    end

    test "a first boot records Docker Swarm" do
      env = boot_env_from_compose!(operator_env())
      assert env["HOMELAB_SEED_SETUP"] == "true"

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_swarm"
    end

    # Setup is incomplete, so every boot seeds again. The operator chose Docker Swarm in
    # the wizard before finishing it.
    test "a boot before setup is finished keeps the orchestrator the wizard recorded" do
      {:ok, _} = Settings.set("orchestrator", "docker_swarm")
      boot_env_from_compose!(operator_env())

      assert MigrationRunner.start_link([]) == :ignore
      refute Settings.setup_completed?()
      assert Settings.get("orchestrator") == "docker_swarm"
    end

    test "set explicitly, the operator's choice is recorded" do
      boot_env_from_compose!([{"HOMELAB_ORCHESTRATOR", "docker_engine"} | operator_env()])

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("orchestrator") == "docker_engine"
    end
  end

  describe "on a daemon that does not answer" do
    setup do
      # Nothing listens on port 1.
      Application.put_env(:homelab, ReqClient, base_url: "http://127.0.0.1:1")
      Process.put(:docker_client, ReqClient)

      on_exit(fn ->
        Application.delete_env(:homelab, ReqClient)
        ReqClient.reset_api_version_cache()
      end)

      :ok
    end

    test "a first boot stops, records nothing, and says the daemon could not be asked" do
      boot_env_from_compose!(operator_env())

      error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

      assert error.message =~ "Could not tell which orchestrator this host runs"
      assert error.message =~ "econnrefused"
      assert Settings.get("orchestrator") == nil
    end
  end
end
