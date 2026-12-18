defmodule Homelab.Orchestrators.DockerEngineSetAsideTest do
  @moduledoc """
  The Docker Engine half of replacing a network-namespace stack as one unit: setting a
  container aside, deploying its replacement beside it, removing it, and bringing it
  back. `Homelab.Deployments.NetnsStackSwapTest` drives these through whole releases;
  these tests pin each call's own guarantees against `Homelab.Test.NetnsDaemon`.
  """

  use Homelab.DataCase, async: false

  @moduletag :capture_log

  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Test.NetnsDaemon

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    on_exit(fn -> Application.delete_env(:homelab, :await_health_interval_ms) end)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)

    {:ok, id} = DockerEngine.deploy(spec())
    {:ok, record} = DockerEngine.set_aside_record(id)
    before = NetnsDaemon.named(daemon, "myapp")

    %{daemon: daemon, id: id, record: record, before: before}
  end

  defp spec(overrides \\ %{}) do
    Map.merge(
      %{
        service_name: "myapp",
        image: "nginx:latest",
        network: "myapp_net",
        env: %{},
        labels: %{"homelab.managed" => "true", "homelab.deployment_id" => "42"},
        memory_limit: 0,
        cpu_limit: 0,
        volumes: [],
        ports: []
      },
      overrides
    )
  end

  defp beside(overrides \\ %{}), do: spec(Map.put(overrides, :previous_set_aside, true))

  test "the record names the container as it runs", ctx do
    assert ctx.record == %{
             "id" => ctx.id,
             "name" => "myapp",
             "deployment_label" => "42",
             "restart_policy" => ctx.before.restart_policy,
             "running" => true
           }

    assert DockerEngine.set_aside_record("gone") == {:error, :not_found}
  end

  test "setting aside stops it, turns its restart policy off and frees its name", ctx do
    assert DockerEngine.set_aside(ctx.record) == :ok

    assert %{id: id, state: "exited", restart_policy: %{"Name" => "no"}} =
             NetnsDaemon.named(ctx.daemon, "myapp-previous")

    assert id == ctx.id
    assert NetnsDaemon.named(ctx.daemon, "myapp") == nil
  end

  test "reinstating gives it back its name and restart policy and starts it", ctx do
    :ok = DockerEngine.set_aside(ctx.record)

    assert DockerEngine.reinstate(ctx.record) == :ok
    assert NetnsDaemon.named(ctx.daemon, "myapp") == %{ctx.before | state: "running"}
    assert NetnsDaemon.connected?(ctx.daemon, ctx.id)
  end

  test "reinstating one that was stopped leaves it stopped", ctx do
    {:ok, _} = NetnsDaemon.stop_container(ctx.daemon, ctx.id)
    {:ok, record} = DockerEngine.set_aside_record(ctx.id)
    :ok = DockerEngine.set_aside(record)

    assert DockerEngine.reinstate(record) == :ok
    assert %{state: "exited", restart_policy: policy} = NetnsDaemon.named(ctx.daemon, "myapp")
    assert policy == ctx.before.restart_policy
  end

  test "reinstating removes the replacement holding the name before starting it", ctx do
    :ok = DockerEngine.set_aside(ctx.record)
    {:ok, new_id} = DockerEngine.deploy(beside())

    assert DockerEngine.reinstate(ctx.record) == :ok
    assert Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id) == [ctx.id]
    assert NetnsDaemon.log(ctx.daemon) |> Enum.take(-2) == [{:remove, new_id}, {:start, ctx.id}]
    assert NetnsDaemon.overlap(ctx.daemon) == []
  end

  test "reinstating refuses a name held by another deployment's container", ctx do
    :ok = DockerEngine.set_aside(ctx.record)

    {:ok, other} =
      DockerEngine.deploy(beside(%{labels: %{"homelab.deployment_id" => "99"}}))

    assert DockerEngine.reinstate(ctx.record) ==
             {:error,
              {:not_reinstated, ctx.id, {:name_held_by_another_container, "myapp", other}}}

    assert %{id: ^other, state: "running"} = NetnsDaemon.named(ctx.daemon, "myapp")
  end

  test "a replacement beside a set-aside container is created on the free name", ctx do
    :ok = DockerEngine.set_aside(ctx.record)

    assert {:ok, new_id} = DockerEngine.deploy(beside())
    assert %{id: ^new_id, state: "running"} = NetnsDaemon.named(ctx.daemon, "myapp")
    assert %{id: id, state: "exited"} = NetnsDaemon.named(ctx.daemon, "myapp-previous")
    assert id == ctx.id
  end

  test "a replacement beside a set-aside container that is not proven is removed", ctx do
    :ok = DockerEngine.set_aside(ctx.record)

    NetnsDaemon.plan(ctx.daemon, "42", %{
      start: {:error, {:http_error, 500, %{"message" => "port is already allocated"}}}
    })

    assert {:error, {:http_error, 500, _}} = DockerEngine.deploy(beside())
    assert Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id) == [ctx.id]
    assert %{state: "exited"} = NetnsDaemon.named(ctx.daemon, "myapp-previous")
  end

  test "a replacement left on the name by an earlier attempt is removed first", ctx do
    :ok = DockerEngine.set_aside(ctx.record)
    {:ok, first} = DockerEngine.deploy(beside())

    assert {:ok, second} = DockerEngine.deploy(beside())
    assert second != first

    assert Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id) == [ctx.id, second]
    assert NetnsDaemon.overlap(ctx.daemon) == []
  end

  test "removing a set-aside container that is already gone succeeds", ctx do
    :ok = DockerEngine.set_aside(ctx.record)

    assert DockerEngine.remove_set_aside(ctx.record) == :ok
    assert NetnsDaemon.containers(ctx.daemon) == []
    assert DockerEngine.remove_set_aside(ctx.record) == :ok
  end
end
