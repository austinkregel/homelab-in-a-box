defmodule Homelab.Infrastructure.GpuPreflightTest do
  @moduledoc """
  `GpuFacts.preflight_swarm/1` is the only thing between a GPU reservation no node can
  meet and a Swarm task that sits `pending` forever: Swarm accepts the service and keeps
  re-queueing the task. So when the daemon cannot be asked which nodes advertise a GPU,
  the preflight fails with that reason instead of letting the deploy through unchecked.
  """

  use ExUnit.Case, async: true

  import Mox

  alias Homelab.Deployments.GpuSpec
  alias Homelab.Infrastructure.GpuFacts
  alias Homelab.Orchestrators.DockerSwarm

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  defp gpu, do: GpuSpec.parse(%{"gpu" => %{"vendor" => "nvidia"}})

  defp spec do
    %{
      service_name: "homelab_acme_ollama",
      image: "ollama/ollama:latest",
      user: nil,
      env: %{},
      volumes: [],
      ports: [],
      network: "homelab_tenant_acme",
      bridge_networks: [],
      labels: %{"homelab.managed" => "true"},
      replicas: 1,
      memory_limit: 536_870_912,
      cpu_limit: 512_000_000,
      gpu: gpu(),
      tenant_id: "1",
      deployment_id: "1",
      service_mode: false,
      health_check: nil
    }
  end

  test "fails with the daemon's reason when the nodes cannot be read" do
    expect(Homelab.Mocks.DockerClient, :get, fn "/nodes", _opts ->
      {:error, {:connection_error, :econnrefused}}
    end)

    assert {:error, {:gpu_check_failed, {:connection_error, :econnrefused}}} =
             GpuFacts.preflight_swarm(gpu())
  end

  test "a Swarm deploy is refused, before any pull or create, when the check cannot run" do
    test = self()

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/nodes", _opts ->
        {:error, {:server_error, 503, "This node is not a swarm manager."}}

      path, _opts ->
        send(test, {:read, path})
        {:error, {:not_found, path}}
    end)

    stub(Homelab.Mocks.DockerClient, :post_stream, fn path, _opts ->
      send(test, {:pulled, path})
      :ok
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
      send(test, {:posted, path})
      {:ok, %{"ID" => "svc"}}
    end)

    assert {:error,
            {:gpu_check_failed, {:server_error, 503, "This node is not a swarm manager."}}} =
             DockerSwarm.deploy(spec())

    refute_received {:pulled, _}
    refute_received {:posted, _}
    refute_received {:read, _}
  end

  test "a request with no GPU asks nothing" do
    assert :ok = GpuFacts.preflight_swarm(nil)
  end
end
