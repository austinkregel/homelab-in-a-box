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

  defp beside(overrides \\ %{}), do: spec(Map.put(overrides, :set_aside, %{}))

  describe "keeping the image that runs" do
    test "is the image the container was created from", ctx do
      assert DockerEngine.running_image(ctx.id, "nginx:latest") ==
               {:ok, NetnsDaemon.image_id_of(ctx.daemon, "nginx:latest")}

      assert DockerEngine.running_image(ctx.id, "nginx:2") == :other_image
      assert DockerEngine.running_image("gone", "nginx:latest") == {:error, :not_found}
    end

    test "runs it by its id once the tag names another image", ctx do
      {:ok, image} = DockerEngine.running_image(ctx.id, "nginx:latest")
      NetnsDaemon.retag(ctx.daemon, "nginx:latest")
      kept = %{service_name: "kept", image_id: image, labels: %{}}

      assert {:error, {:image_changed_since_pull, "nginx:latest", ^image, _other}} =
               DockerEngine.deploy(spec(kept))

      assert {:ok, id} = DockerEngine.deploy(spec(Map.put(kept, :keep_image, true)))

      assert NetnsDaemon.named(ctx.daemon, "kept") |> Map.take([:id, :image]) ==
               %{id: id, image: image}
    end
  end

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

  # What a deploy created after the slug that is part of the name was changed.
  test "reinstating removes what the deploy created under another name first", ctx do
    :ok = DockerEngine.set_aside(ctx.record)
    {:ok, new_id} = DockerEngine.deploy(beside(%{service_name: "renamed"}))

    {:ok, other} =
      DockerEngine.deploy(
        spec(%{service_name: "other", labels: %{"homelab.deployment_id" => "99"}})
      )

    record = Map.put(ctx.record, "created", ["renamed", "other", "gone", ctx.id])
    assert DockerEngine.reinstate(record) == :ok

    assert Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id) == [ctx.id, other]
    assert NetnsDaemon.log(ctx.daemon) |> Enum.take(-2) == [{:remove, new_id}, {:start, ctx.id}]
    assert NetnsDaemon.overlap(ctx.daemon) == []
  end

  describe "a deploy under another name" do
    test "replaces the container the deployment has", ctx do
      assert {:ok, new_id} = DockerEngine.deploy(spec(%{service_name: "new", replaces: ctx.id}))
      assert [%{id: ^new_id, name: "new"}] = NetnsDaemon.containers(ctx.daemon)
      assert NetnsDaemon.overlap(ctx.daemon) == []
    end

    test "leaves one that HIAB did not make for this deployment", ctx do
      labels = %{"homelab.deployment_id" => "99"}
      spec = spec(%{service_name: "new", replaces: ctx.id, labels: labels})
      assert {:ok, _} = DockerEngine.deploy(spec)
      assert NetnsDaemon.named(ctx.daemon, "myapp") == ctx.before
    end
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
