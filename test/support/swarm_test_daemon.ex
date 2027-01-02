defmodule Homelab.SwarmTestDaemon do
  @moduledoc """
  Points the Docker client at a real Swarm manager for an `:integration` test, or at a
  real daemon outside a swarm (`use_plain!/1`).

  The manager is the one at `HOMELAB_TEST_DOCKER_URL`: a throwaway `docker:27-dind`
  started with `--host=tcp://0.0.0.0:2375`, `docker swarm init` run in it, and its port
  published on 127.0.0.1. Never point it at a daemon that runs anything else: the tests
  create and remove services and networks on it.

  The daemon outside a swarm is at `HOMELAB_TEST_PLAIN_DOCKER_URL`: another throwaway
  `docker:27-dind`, left as it starts. Its networks are bridges, which keep containers
  apart in another way than a swarm's overlays do.

  The base URL is the client's app config, so it is set for the test and removed after
  it, along with the API version the client negotiated with that daemon.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Homelab.Docker.{Client, ReqClient}
  alias Homelab.LiveStack

  @doc """
  Routes the test's Docker client to the daemon and asserts it is an active Swarm
  manager.

  `global: true` routes the app's client too, for code under test that runs in its own
  process (the reconciler); the previous client is put back after the test.
  """
  def use!(opts \\ []) do
    use_daemon!(url!("HOMELAB_TEST_DOCKER_URL", "a throwaway Swarm manager"), opts)

    assert {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}} =
             Client.get("/info")

    :ok
  end

  @doc "Routes the test's Docker client to the daemon outside a swarm. Options as `use!/1`."
  def use_plain!(opts \\ []) do
    url = url!("HOMELAB_TEST_PLAIN_DOCKER_URL", "a throwaway daemon outside a swarm")
    use_daemon!(url, opts)
    assert {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}} = Client.get("/info")
    :ok
  end

  defp use_daemon!(url, opts) do
    Application.put_env(:homelab, ReqClient, base_url: url)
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
  end

  @doc """
  Pulls `image` (`"name:tag"`) into the daemon unless it is already there. Creating a
  container needs the image present; a service pulls its own.
  """
  def pull!(image) do
    case Client.get("/images/#{image}/json") do
      {:ok, %{"Id" => _}} ->
        :ok

      {:error, {:not_found, _}} ->
        {name, tag} = ReqClient.split_image_ref(image)

        assert :ok = Client.post_stream("/images/create?fromImage=#{name}&tag=#{tag}")
        assert {:ok, %{"Id" => _}} = Client.get("/images/#{image}/json")
        :ok
    end
  end

  @doc """
  Removes the service `id` after the test, with the networks called `networks`, and waits
  until both and the containers of its tasks are gone. Swarm stops those containers after
  it has removed the service, and until then they are on its networks.
  """
  def remove_service_after!(id, name, networks) do
    url = ReqClient.base_url()

    on_exit(fn ->
      assert {:ok, %Req.Response{status: status}} =
               Req.delete("#{url}/services/#{id}", retry: false)

      assert status in [200, 404]

      LiveStack.eventually(fn -> task_containers(url, name) end, &(&1 == []), 60)
      for network <- networks, do: LiveStack.remove_network!("#{url}/networks/#{network}")
    end)
  end

  defp task_containers(url, service) do
    filters = Jason.encode!(%{"label" => ["com.docker.swarm.service.name=#{service}"]})

    assert {:ok, %Req.Response{status: 200, body: containers}} =
             Req.get("#{url}/containers/json",
               params: [all: true, filters: filters],
               retry: false
             )

    Enum.flat_map(containers, & &1["Names"])
  end

  @doc """
  Creates a container named `name` from the Engine API `body` and returns its id. It is
  force-removed after the test.

  The removal goes to the daemon's URL directly rather than through the client's app
  config, which `use!/1` puts back when its own `on_exit` runs.
  """
  def create_container!(name, body) do
    url = ReqClient.base_url()

    assert {:ok, %{"Id" => id}} = Client.post("/containers/create?name=#{name}", body)

    on_exit(fn ->
      assert {:ok, %Req.Response{status: status}} =
               Req.delete("#{url}/containers/#{id}", params: [force: true, v: true], retry: false)

      assert status in [204, 404]
    end)

    id
  end

  defp url!(variable, daemon) do
    System.get_env(variable) ||
      raise "the :integration tests need #{variable}, the TCP URL of #{daemon} " <>
              "(see Homelab.SwarmTestDaemon)"
  end
end
