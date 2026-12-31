defmodule Homelab.Orchestrators.DockerSwarmDaemonTest do
  @moduledoc """
  Service updates outside a deploy, against a real Swarm manager (`:integration`; see
  `Homelab.SwarmTestDaemon`).

  A restart and a publish each post a service update, and Swarm rolls a failed one back
  under the stored `FailureAction: rollback`. They wait for Swarm's verdict on it and
  return that, so a failure is reported, not hidden by the rollback.

  The reconciler publishes every routed running deployment on every pass. Against a
  service already attached to the network its route runs over, that changes nothing: Swarm stores
  the attachment by network ID, and the publish compares IDs.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag timeout: 180_000

  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.RouteNetwork
  alias Homelab.Docker.Client
  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.Services.Reconciler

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

  # The update's task exits 3, so Swarm rolls the update back, and the call reports that
  # with why the new task failed, once the previous spec runs again.
  #
  # On docker 27.5.1 Swarm records some of these rollbacks as "update completed" (see
  # `DockerSwarm`'s `confirm_completed/3`): the service then holds the previous spec and
  # no `PreviousSpec`. Either way the update failed.
  defp assert_rolled_back(id, result) do
    assert {:error, {:update_rolled_back, ^id, [_ | _] = reasons}} = result
    assert Enum.all?(reasons, &(&1 =~ "failed: task: non-zero exit (3)")), inspect(reasons)

    assert {:ok, %{"UpdateStatus" => %{"State" => state}} = service} =
             Client.get("/services/#{id}")

    assert state in ["rollback_completed", "completed"]
    assert service["PreviousSpec"] == nil

    assert {:ok, tasks} =
             Client.get(
               "/tasks?filters=" <>
                 URI.encode(Jason.encode!(%{"service" => [id], "_up-to-date" => ["true"]}))
             )

    assert [%{"Status" => %{"State" => "running"}}] =
             Enum.filter(tasks, &(&1["DesiredState"] == "running"))
  end

  test "a restart whose new task fails is reported rolled back", %{name: name} do
    id = deploy_running!(spec(name))
    poison!(name)

    result =
      case DockerSwarm.restart(id) do
        :ok -> {:ok, id}
        error -> error
      end

    assert_rolled_back(id, result)
  end

  test "a publish whose new task fails is reported rolled back, and leaves the network off",
       %{name: name} do
    id = deploy_running!(spec(name))
    network = "#{name}-routing"
    network_id = attachable_network!(network)
    poison!(name)

    result =
      case DockerSwarm.publish(id, network) do
        :ok -> {:ok, id}
        {:error, {:ingress_update_failed, ^id, reason}} -> {:error, reason}
      end

    assert_rolled_back(id, result)

    assert {:ok, %{"Spec" => %{"TaskTemplate" => %{"Networks" => networks}}}} =
             Client.get("/services/#{id}")

    refute Enum.any?(networks, &(&1["Target"] == network_id))
  end

  # The update's task runs past Swarm's Monitor window (5s) and then exits 3, so Swarm
  # records the update `completed` with the failed spec in place. Reading the service
  # only after that (the interval below), the restart finds the ended task and rolls the
  # service back with `rollback=previous`. Stop-first holds through both: no two of the
  # service's containers ever run at once.
  test "a restart whose new task fails after Swarm's monitor window is rolled back",
       %{name: name} do
    command = [
      "sh",
      "-c",
      "trap 'exit 0' TERM; " <>
        "[ -f /data/poison ] && { rm /data/poison; sleep 8; exit 3; }; " <>
        "echo start #{name} >> /data/log; sleep 100000 & wait"
    ]

    id = deploy_running!(spec(name, %{command: command}))
    poison!(name)

    assert {:ok, before} = Client.get("/services/#{id}")
    assert [first] = running_containers(id)

    assert {:ok, events} =
             Client.stream_events(%{
               "type" => ["container"],
               "event" => ["start", "die"],
               "label" => ["com.docker.swarm.service.name=#{name}"]
             })

    Application.put_env(:homelab, :await_health_interval_ms, 20_000)
    on_exit(fn -> Application.delete_env(:homelab, :await_health_interval_ms) end)

    assert {:error, {:update_rolled_back, ^id, [_ | _] = reasons}} = DockerSwarm.restart(id)
    assert Enum.all?(reasons, &(&1 =~ "failed: task: non-zero exit (3)")), inspect(reasons)

    assert {:ok, now} = Client.get("/services/#{id}")
    assert now["UpdateStatus"]["State"] in ["rollback_completed", "completed"]

    assert now["Spec"]["TaskTemplate"]["ForceUpdate"] ==
             before["Spec"]["TaskTemplate"]["ForceUpdate"]

    assert [restored] = running_containers(id)
    refute restored == first

    received = events_until_start(events, restored)
    Req.cancel_async_response(events)
    assert most_running_at_once(first, received) == 1
  end

  defp running_containers(id) do
    assert {:ok, tasks} =
             Client.get(
               "/tasks?filters=" <>
                 URI.encode(Jason.encode!(%{"service" => [id], "_up-to-date" => ["true"]}))
             )

    for %{"DesiredState" => "running", "Status" => %{"State" => "running"} = status} <- tasks,
        do: status["ContainerStatus"]["ContainerID"]
  end

  # The service's container events, up to and including the start of `container`.
  defp events_until_start(events, container, acc \\ []) do
    receive do
      message ->
        case Req.parse_message(events, message) do
          {:ok, chunks} ->
            received =
              acc ++
                for {:data, data} <- chunks,
                    line <- String.split(data, "\n", trim: true),
                    do: Jason.decode!(line)

            if Enum.any?(received, &match?(%{"Action" => "start", "id" => ^container}, &1)),
              do: received,
              else: events_until_start(events, container, received)

          :unknown ->
            events_until_start(events, container, acc)
        end
    after
      60_000 -> flunk("no start event for #{container} within 60s: #{inspect(acc)}")
    end
  end

  # Containers running at once, counting from `first`, which ran before the events.
  defp most_running_at_once(first, events) do
    {_running, most} =
      Enum.reduce(events, {MapSet.new([first]), 1}, fn
        %{"Action" => "start", "id" => container}, {running, most} ->
          running = MapSet.put(running, container)
          {running, max(most, MapSet.size(running))}

        %{"Action" => "die", "id" => container}, {running, most} ->
          {MapSet.delete(running, container), most}
      end)

    most
  end

  for {where, network} <- [
        {"on its route network", :own},
        {"still on the network it shares with HIAB", :shared}
      ] do
    test "a reconciler pass leaves a routed, running service #{where} as it is", ctx do
      left_as_it_is!(ctx.name, unquote(network))
    end
  end

  defp left_as_it_is!(name, where) do
    deployment =
      insert(:deployment,
        tenant: insert(:tenant),
        app_template: insert(:app_template),
        domain: "#{name}.example.test",
        status: :pending
      )

    network =
      if where == :own,
        do: RouteNetwork.name(deployment),
        else: Homelab.Infrastructure.internal_network()

    network_id = attachable_network!(network)
    service = spec(name, %{routing_networks: [network]})
    service = put_in(service.labels["traefik.swarm.network"], network)
    id = deploy_running!(service)
    {:ok, _} = Deployments.update_deployment(deployment, %{status: :running, external_id: id})

    # The reconciler treats a route on Swarm differently from one on Docker Engine, and
    # tells them apart by the configured driver.
    Homelab.StackDaemon.put_env(:orchestrator, DockerSwarm)

    # Running long enough to count as stable, so the pass holds the route up whatever
    # health Swarm reports.
    Application.put_env(:homelab, :reconciler, stable_ms: 0)
    on_exit(fn -> Application.delete_env(:homelab, :reconciler) end)

    insert(:user, role: :admin)

    assert {:ok, before} = Client.get("/services/#{id}")

    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now(60_000)
    :ok = Reconciler.sync_now(60_000)

    assert {:ok, now} = Client.get("/services/#{id}")

    attachments =
      &Enum.count(&1["Spec"]["TaskTemplate"]["Networks"], fn n -> n["Target"] == network_id end)

    assert {now["Version"], attachments.(now)} == {before["Version"], 1}
  end
end
