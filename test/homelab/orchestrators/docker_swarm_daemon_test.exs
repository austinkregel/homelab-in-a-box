defmodule Homelab.Orchestrators.DockerSwarmDaemonTest do
  @moduledoc """
  Service updates outside a deploy, against a real Swarm manager (`:integration`; see
  `Homelab.SwarmTestDaemon`).

  A restart and a publish each post a service update, and Swarm rolls a failed one back
  under the stored `FailureAction: rollback`. They wait for Swarm's verdict on it and
  return that, so a failure is reported, not hidden by the rollback.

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

  # Creates the service and returns once the daemon has started its task's container,
  # which it reports on its event stream.
  defp deploy_running!(spec) do
    assert {:ok, events} =
             Client.stream_events(%{
               "type" => ["container"],
               "event" => ["start"],
               "label" => ["com.docker.swarm.service.name=#{spec.service_name}"]
             })

    assert {:ok, id} = DockerSwarm.deploy(spec)
    on_exit(fn -> :ok = DockerSwarm.undeploy(id) end)

    await_event!(events)
    Req.cancel_async_response(events)
    id
  end

  defp await_event!(events) do
    receive do
      message ->
        case Req.parse_message(events, message) do
          {:ok, [data: data]} when data != "" -> :ok
          {:ok, _} -> await_event!(events)
          :unknown -> await_event!(events)
          {:error, reason} -> flunk("the daemon's event stream failed: #{inspect(reason)}")
        end
    after
      60_000 -> flunk("the daemon started no container for the service within 60s")
    end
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

  # What the call returned must be the verdict Swarm has recorded by then.
  #
  # Swarm does not always roll back an update whose new task failed: on docker 27.5.1 it
  # recorded "update completed" in some runs of this very scenario, after placing a fresh
  # task on the new spec (which runs, the poison being spent). Either way the call says
  # what Swarm decided, and a rollback is reported with why the new task failed.
  defp assert_swarm_verdict(id, result) do
    assert {:ok, %{"UpdateStatus" => status}} = Client.get("/services/#{id}")

    case status["State"] do
      "rollback_completed" ->
        assert {:error, {:update_rolled_back, ^id, [_ | _] = reasons}} = result
        assert Enum.all?(reasons, &(&1 =~ "failed: task: non-zero exit (3)")), inspect(reasons)

      "completed" ->
        assert result == {:ok, id}
    end
  end

  test "a restart returns Swarm's verdict on the update it posts", %{name: name} do
    id = deploy_running!(spec(name))
    poison!(name)

    result =
      case DockerSwarm.restart(id) do
        :ok -> {:ok, id}
        error -> error
      end

    assert_swarm_verdict(id, result)
  end

  test "a publish returns Swarm's verdict on the update it posts", %{name: name} do
    id = deploy_running!(spec(name))
    network = "#{name}-routing"
    attachable_network!(network)
    poison!(name)

    result =
      case DockerSwarm.publish(id, network) do
        :ok -> {:ok, id}
        {:error, {:ingress_update_failed, ^id, reason}} -> {:error, reason}
      end

    assert_swarm_verdict(id, result)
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
