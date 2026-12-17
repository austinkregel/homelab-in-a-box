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

  alias Homelab.Docker.{Client, ReqClient}

  @doc """
  Routes the test's Docker client to the daemon and asserts it is an active Swarm
  manager.

  `global: true` routes the app's client too, for code under test that runs in its own
  process (the reconciler); the previous client is put back after the test.
  """
  def use!(opts \\ []) do
    Application.put_env(:homelab, ReqClient, base_url: url!())
    Process.put(:docker_client, ReqClient)

    previous = Application.get_env(:homelab, :docker_client)

    if Keyword.get(opts, :global, false) do
      Application.put_env(:homelab, :docker_client, ReqClient)
    end

    on_exit(fn ->
      Application.put_env(:homelab, :docker_client, previous)
      Application.delete_env(:homelab, ReqClient)
      ReqClient.reset_api_version_cache()
    end)

    assert {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}} =
             Client.get("/info")

    :ok
  end

  @doc """
  Pulls `image` (`"name:tag"`) into the daemon unless it is already there. Creating a
  container needs the image present; a service pulls its own.
  """
  def pull!(image) do
    {name, tag} = ReqClient.split_image_ref(image)

    assert :ok = Client.post_stream("/images/create?fromImage=#{name}&tag=#{tag}")
    assert {:ok, %{"Id" => _}} = Client.get("/images/#{image}/json")
    :ok
  end

  @doc """
  Creates a container named `name` from the Engine API `body` and returns its id. It is
  force-removed after the test.

  The removal goes to the daemon's URL directly rather than through the client's app
  config, which `use!/1` puts back when its own `on_exit` runs.
  """
  def create_container!(name, body) do
    url = url!()

    assert {:ok, %{"Id" => id}} = Client.post("/containers/create?name=#{name}", body)

    on_exit(fn ->
      assert {:ok, %Req.Response{status: status}} =
               Req.delete("#{url}/containers/#{id}", params: [force: true], retry: false)

      assert status in [204, 404]
    end)

    id
  end

  defp url! do
    System.get_env("HOMELAB_TEST_DOCKER_URL") ||
      raise "the :integration tests need HOMELAB_TEST_DOCKER_URL, the TCP URL of a " <>
              "throwaway Swarm manager (see Homelab.SwarmTestDaemon)"
  end
end
