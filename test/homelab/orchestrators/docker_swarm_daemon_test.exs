defmodule Homelab.Orchestrators.DockerSwarmDaemonTest do
  @moduledoc """
  Service updates outside a deploy, against a real Swarm manager (`:integration`; see
  `Homelab.SwarmTestDaemon`).

  A restart and a publish each post a service update, and Swarm rolls a failed one back
  under the stored `FailureAction: rollback`. They return Swarm's verdict on it, so a
  failure is reported, not hidden by the rollback.

  The reconciler publishes every routed running deployment on every pass. Against a
  service already attached to the ingress network, that changes nothing: Swarm stores
  the attachment by network ID, and the publish compares IDs.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag timeout: 180_000

  import Mox
  import Homelab.Factory

  alias Homelab.Docker.Client
  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.Services.Reconciler

  setup :set_mox_global

  setup do
    # The reconciler and the `on_exit` cleanups run in processes of their own.
    Homelab.SwarmTestDaemon.use!(global: true)
    name = "hiabtest#{System.unique_integer([:positive])}"
    %{name: name}
  end

  # Exits 3 once, the first time it starts after `poison!/1`, and runs otherwise: the
  # update's task fails, and the task the rollback puts back runs.
  defp once_failing(name) do
    [
      "sh",
      "-c",
      "trap 'exit 0' TERM; " <>
        "[ -f /data/poison ] && { rm /data/poison; exit 3; }; " <>
        "echo start #{name} >> /data/log; sleep 100000 & wait"
    ]
  end

  defp spec(name, extra \\ %{}) do
    Map.merge(
      %{
        service_name: name,
        image: "alpine:3",
        env: %{},
        command: once_failing(name),
        volumes: [%{source: "#{name}-data", target: "/data", type: "volume"}],
        network: "#{name}_net",
        ports: [],
        labels: %{"homelab.managed" => "true", "homelab.deployment_id" => name},
        replicas: 1,
        memory_limit: 0,
        cpu_limit: 0
      },
      extra
    )
  end

  defp deploy_running!(spec) do
    assert {:ok, id} = DockerSwarm.deploy(spec)
    on_exit(fn -> :ok = DockerSwarm.undeploy(id) end)
    assert {:ok, %{state: :running}} = Homelab.IntegrationCase.wait_for_service(id, :running)
    id
  end

  # Marks the service's volume so its next task exits 3. The marking container has
  # ended once `/wait` answers.
  defp poison!(name) do
    assert {:ok, %{"Id" => container}} =
             Client.post("/containers/create?name=#{name}-poison", %{
               "Image" => "alpine:3",
               "Cmd" => ["touch", "/data/poison"],
               "HostConfig" => %{"Binds" => ["#{name}-data:/data"]}
             })

    assert {:ok, _} = Client.post("/containers/#{container}/start")
    assert {:ok, %{"StatusCode" => 0}} = Client.post("/containers/#{container}/wait")
    assert {:ok, _} = Client.delete("/containers/#{container}")
  end

  defp attachable_network!(name) do
    case Client.get("/networks/#{name}") do
      {:ok, %{"Id" => id}} ->
        id

      {:error, {:not_found, _}} ->
        assert {:ok, %{"Id" => id}} =
                 Client.post("/networks/create", %{
                   "Name" => name,
                   "Driver" => "overlay",
                   "Attachable" => true
                 })

        id
    end
  end

  defp exits_3?(reason), do: reason =~ "failed: task: non-zero exit (3)"

  test "a restart Swarm rolls back fails with why the new task failed", %{name: name} do
    id = deploy_running!(spec(name))
    poison!(name)

    assert {:error, {:update_rolled_back, ^id, [_ | _] = reasons}} = DockerSwarm.restart(id)
    assert Enum.all?(reasons, &exits_3?/1), inspect(reasons)
  end

  test "a publish Swarm rolls back fails with why the new task failed", %{name: name} do
    id = deploy_running!(spec(name))
    network = "#{name}-routing"
    attachable_network!(network)
    poison!(name)

    assert {:error, {:ingress_update_failed, ^id, {:update_rolled_back, ^id, [_ | _] = reasons}}} =
             DockerSwarm.publish(id, network)

    assert Enum.all?(reasons, &exits_3?/1), inspect(reasons)
  end

  test "a reconciler pass leaves a routed, running service as it is", %{name: name} do
    ingress = Homelab.Infrastructure.internal_network()
    ingress_id = attachable_network!(ingress)
    id = deploy_running!(spec(name, %{routing_networks: [ingress]}))

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, &DockerSwarm.list_services/0)
    |> stub(:publish, &DockerSwarm.publish/2)
    |> stub(:unpublish, &DockerSwarm.unpublish/2)

    # Running long enough to count as stable, so the pass holds the route up whatever
    # health Swarm reports.
    Application.put_env(:homelab, :reconciler, stable_ms: 0)
    on_exit(fn -> Application.delete_env(:homelab, :reconciler) end)

    insert(:user, role: :admin)

    insert(:deployment,
      tenant: insert(:tenant),
      app_template: insert(:app_template),
      domain: "#{name}.example.test",
      status: :running,
      external_id: id
    )

    assert {:ok, before} = Client.get("/services/#{id}")

    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now(60_000)
    :ok = Reconciler.sync_now(60_000)

    assert {:ok, now} = Client.get("/services/#{id}")

    attachments =
      &Enum.count(&1["Spec"]["TaskTemplate"]["Networks"], fn n -> n["Target"] == ingress_id end)

    assert {now["Version"], attachments.(now)} == {before["Version"], 1}
  end
end
