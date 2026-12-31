defmodule Homelab.Deployments.ReleaseMarksRunningTest do
  @moduledoc """
  A release that saw its deployments up marks them `:running` before it lets go of them.
  From then on they are the reconciler's, whose ingress invariant takes the route from a
  deployment that is not `:running`.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases}
  alias Homelab.Services.Reconciler

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)

    for {key, value} <- [
          ingress_proxy_ensurer: fn -> {:ok, :already_running} end,
          await_health_interval_ms: 1
        ] do
      Application.put_env(:homelab, key, value)
      on_exit(fn -> Application.delete_env(:homelab, key) end)
    end

    test_pid = self()
    looks(fn id, _look -> up(id) end)

    Homelab.Mocks.Orchestrator
    |> stub(:pull, fn spec -> {:ok, "sha256:" <> spec.image} end)
    |> stub(:deploy, fn spec -> {:ok, "new-" <> spec.deployment_id} end)
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:publish, fn _id, _network -> :ok end)
    |> stub(:unpublish, fn id, _network ->
      send(test_pid, {:unpublished, id})
      :ok
    end)

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now(10_000)
    %{tenant: insert(:tenant, slug: "acme")}
  end

  defp up(id, extra \\ %{}),
    do: {:ok, Map.merge(%{id: id, state: :running, health: :none, labels: labels()}, extra)}

  defp labels, do: %{"homelab.managed" => "true"}

  # `answer` is given the container and how many times it has been looked at. The release of
  # an app without a name looks once in its health step, which waits for nothing here, and
  # once at its end.
  defp looks(answer) do
    {:ok, count} = Agent.start_link(fn -> %{} end)

    stub(Homelab.Mocks.Orchestrator, :get_service, fn id ->
      look =
        Agent.get_and_update(
          count,
          &{Map.get(&1, id, 0) + 1, Map.update(&1, id, 1, fn n -> n + 1 end)}
        )

      answer.(id, look)
    end)
  end

  defp app(ctx, slug, attrs \\ []) do
    {template, attrs} = Keyword.pop(attrs, :template, [])

    insert(
      :deployment,
      Keyword.merge(
        [
          tenant: ctx.tenant,
          app_template:
            insert(:app_template, Keyword.merge([slug: slug, health_check: %{}], template)),
          domain: "#{slug}.acme.test",
          status: :running,
          external_id: "old-#{slug}"
        ],
        attrs
      )
    )
  end

  # One whose previous container's stop the event listener has recorded.
  defp unnamed(ctx, attrs \\ []),
    do: app(ctx, "blog", [domain: nil, status: :stopped] ++ attrs)

  defp reload(deployment), do: Deployments.get_deployment!(deployment.id)
  defp run({:ok, release}), do: ReleaseRunner.run(release.id, owner: "t")

  for {kind, plan} <- [
        {"a config save", :reconverge_release},
        {"a start", :start_deployment},
        {"a deploy", :deploy_release}
      ] do
    test "#{kind}: the app is running when its release ends, and keeps its route", ctx do
      app = app(ctx, "blog")
      new = "new-#{app.id}"
      stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, [elem(up(new), 1)]} end)
      Phoenix.PubSub.subscribe(Homelab.PubSub, "deployments:status")

      # The previous container's stop, as the event listener records it.
      {:ok, _} = Deployments.transition_status(app, :stopped, [:running])

      assert run(apply(Deployments, unquote(plan), [reload(app)])) == :ok
      assert %{status: :running, external_id: ^new} = reload(app)
      id = app.id
      assert_received {:deployment_status, ^id, :running}

      :ok = Reconciler.sync_now(10_000)
      assert reload(app).status == :running
      refute_received {:unpublished, _}
    end
  end

  test "so is everything deployed along with it", ctx do
    database = app(ctx, "postgres", domain: nil, status: :pending, external_id: nil)
    app = app(ctx, "blog", status: :pending, external_id: nil)

    assert run(Deployments.deploy_release(app, [database])) == :ok
    for deployment <- [app, database], do: assert(reload(deployment).status == :running)
  end

  test "a stop recorded after the container came up does not outlast the release", ctx do
    app = unnamed(ctx)

    looks(fn id, look ->
      if look == 1 do
        app
        |> Deployments.transition_status(:failed, [:deploying], error: "Container exited")
        |> elem(0)
      end

      up(id)
    end)

    assert run(Deployments.reconverge_release(app)) == :ok
    assert %{status: :running, error_message: nil} = reload(app)
  end

  test "an app that went down since its health step is not marked", ctx do
    app = unnamed(ctx)

    looks(fn
      id, 1 -> up(id)
      id, _later -> up(id, %{state: :stopped})
    end)

    assert run(Deployments.reconverge_release(app)) == :ok
    assert reload(app).status == :deploying
  end

  test "nor is one whose healthcheck fails since", ctx do
    app = unnamed(ctx, template: [health_check: %{"command" => "true"}])

    looks(fn
      id, 1 -> up(id, %{health: :healthy})
      id, _later -> up(id, %{health: :unhealthy})
    end)

    assert run(Deployments.reconverge_release(app)) == :ok
    assert reload(app).status == :deploying
  end

  test "nor is one the operator stopped", ctx do
    app = unnamed(ctx)

    looks(fn id, look ->
      if look == 2, do: {:ok, _} = Deployments.stop_deployment(reload(app))
      up(id)
    end)

    assert run(Deployments.reconverge_release(app)) == :ok
    assert %{status: :stopped, stop_reason: :operator, external_id: nil} = reload(app)
  end

  test "an orchestrator that does not answer leaves what the health step saw", ctx do
    app = unnamed(ctx)

    looks(fn
      id, 1 -> up(id)
      _id, _later -> {:error, :timeout}
    end)

    assert run(Deployments.reconverge_release(app)) == :ok
    assert reload(app).status == :running
  end

  test "a runner that lost its lease marks nothing", ctx do
    app = unnamed(ctx)
    {:ok, release} = Deployments.reconverge_release(app)

    for step <- release.steps, step.type != :await_health do
      {:ok, _} = Releases.transition_step(step, :completed, [:pending])
    end

    looks(fn id, 1 ->
      Repo.update_all(Homelab.Deployments.Release, set: [lease_owner: "other"])
      up(id)
    end)

    assert {:cancel, {:lease_lost, "other"}} = ReleaseRunner.run(release.id, owner: "t")
    assert reload(app).status == :stopped
  end
end
