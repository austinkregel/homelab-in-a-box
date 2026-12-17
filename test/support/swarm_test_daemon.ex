defmodule Homelab.SwarmTestDaemon do
  @moduledoc """
  Points the Docker client at a real Swarm manager for an `:integration` test.

  The manager is the one at `HOMELAB_TEST_DOCKER_URL`: a throwaway `docker:27-dind`
  started with `--host=tcp://0.0.0.0:2375`, `docker swarm init` run in it, and its port
  published on 127.0.0.1. Never point it at a daemon that runs anything else: the tests
  create and remove services and networks on it.

  The base URL is the client's app config, so it is set for the test and removed after
  it, along with the API version the client negotiated with that daemon.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks

  @doc """
  Routes the test's Docker client to the daemon and asserts it is an active Swarm
  manager.

  `global: true` routes the app's client too, for code under test that runs in its own
  process (the reconciler); the previous client is put back after the test.
  """
  def use!(opts \\ []) do
    url =
      System.get_env("HOMELAB_TEST_DOCKER_URL") ||
        raise "the :integration tests need HOMELAB_TEST_DOCKER_URL, the TCP URL of a " <>
                "throwaway Swarm manager (see Homelab.SwarmTestDaemon)"

    Application.put_env(:homelab, Homelab.Docker.ReqClient, base_url: url)
    Process.put(:docker_client, Homelab.Docker.ReqClient)

    previous = Application.get_env(:homelab, :docker_client)

    if Keyword.get(opts, :global, false) do
      Application.put_env(:homelab, :docker_client, Homelab.Docker.ReqClient)
    end

    on_exit(fn ->
      Application.put_env(:homelab, :docker_client, previous)
      Application.delete_env(:homelab, Homelab.Docker.ReqClient)
      Homelab.Docker.ReqClient.reset_api_version_cache()
    end)

    assert {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}} =
             Homelab.Docker.Client.get("/info")

    :ok
  end
end
