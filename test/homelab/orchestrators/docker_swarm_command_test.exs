defmodule Homelab.Orchestrators.DockerSwarmCommandTest do
  @moduledoc """
  What a Swarm service create or update says about the entrypoint and the command.

  `ContainerSpec.Command` is the entrypoint and `ContainerSpec.Args` the command. Swarm's
  executor reads `Command` only when it is non-empty (moby
  daemon/cluster/executor/container/container.go, `containerConfig.config()`), so an
  empty list there is the same as none, and the image's entrypoint runs. A cleared
  entrypoint with a command is sent as `Command: <command>`, which runs exactly what the
  Engine runs for `Entrypoint: [], Cmd: <command>`. With no command, the Engine would run
  the image's own command with no entrypoint, which a service spec cannot say, so the
  deploy is refused.
  """

  use ExUnit.Case, async: true

  import Mox

  alias Homelab.Orchestrators.DockerSwarm

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    test = self()

    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

      "/networks/" <> _, _opts ->
        {:ok, %{"Driver" => "overlay"}}

      "/services/" <> _, _opts ->
        {:ok, %{"ID" => "svc1", "Version" => %{"Index" => 7}}}
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      send(test, {:posted, path, body})
      {:ok, %{"ID" => "svc1"}}
    end)

    :ok
  end

  defp spec(overrides) do
    Map.merge(
      %{
        service_name: "homelab_dev_app",
        image: "nginx:1.27",
        env: %{},
        volumes: [],
        ports: [],
        network: "homelab_tenant_dev",
        labels: %{"homelab.managed" => "true"},
        replicas: 1,
        memory_limit: 536_870_912,
        cpu_limit: 512_000_000,
        tenant_id: "1",
        deployment_id: "1"
      },
      overrides
    )
  end

  defp container_spec_for(overrides) do
    assert {:ok, "svc1"} = DockerSwarm.deploy(spec(overrides))
    assert_received {:posted, "/services/create", body}
    get_in(body, ["TaskTemplate", "ContainerSpec"])
  end

  test "an emptied entrypoint with a command runs the command as the entrypoint" do
    container = container_spec_for(%{entrypoint: [], command: ["nginx", "-g", "daemon off;"]})

    assert container["Command"] == ["nginx", "-g", "daemon off;"]
    refute Map.has_key?(container, "Args")
  end

  test "an emptied entrypoint with an inherited command is refused" do
    assert {:error, {:unsupported_on_swarm, :cleared_entrypoint, message}} =
             DockerSwarm.deploy(spec(%{entrypoint: [], command: nil}))

    assert message =~ "entrypoint"
    refute_received {:posted, "/services/create", _body}
  end

  test "an emptied entrypoint with an emptied command is refused" do
    assert {:error, {:unsupported_on_swarm, :cleared_entrypoint, _message}} =
             DockerSwarm.deploy(spec(%{entrypoint: [], command: []}))

    refute_received {:posted, "/services/create", _body}
  end

  test "an update with an emptied entrypoint and no command is refused" do
    assert {:error, {:unsupported_on_swarm, :cleared_entrypoint, _message}} =
             DockerSwarm.update("svc1", spec(%{entrypoint: [], command: nil}))

    refute_received {:posted, _path, _body}
  end

  test "an update with an emptied entrypoint and a command runs the command" do
    assert :ok = DockerSwarm.update("svc1", spec(%{entrypoint: [], command: ["serve"]}))
    assert_received {:posted, "/services/svc1/update?version=7", body}

    container = get_in(body, ["TaskTemplate", "ContainerSpec"])
    assert container["Command"] == ["serve"]
    refute Map.has_key?(container, "Args")
  end

  test "a set entrypoint and command go to Command and Args" do
    container = container_spec_for(%{entrypoint: ["/entrypoint.sh"], command: ["serve"]})

    assert container["Command"] == ["/entrypoint.sh"]
    assert container["Args"] == ["serve"]
  end

  test "an inherited entrypoint and command are left out" do
    container = container_spec_for(%{entrypoint: nil, command: nil})

    refute Map.has_key?(container, "Command")
    refute Map.has_key?(container, "Args")
  end
end
