defmodule Homelab.Deployments.StartUnderLeaseTest do
  @moduledoc """
  Start and recreate replace a deployment's container through a release, which holds the
  deployment's lease for as long as the container is being replaced. The reconciler and
  every other release leave a leased deployment to its release, so none of them acts on
  it mid-start.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Release, ReleaseRunner, Releases}
  alias Homelab.Services.Reconciler

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)

    on_exit(fn ->
      Application.delete_env(:homelab, :ingress_proxy_ensurer)
      Application.delete_env(:homelab, :await_health_interval_ms)
    end)

    test_pid = self()

    Homelab.Mocks.Orchestrator
    |> stub(:pull, fn spec -> {:ok, "sha256:" <> spec.image} end)
    |> stub(:get_service, fn id ->
      {:ok, %{id: id, state: :running, health: :healthy, labels: %{}}}
    end)
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:publish, fn id, _network ->
      send(test_pid, {:published, id})
      :ok
    end)
    |> stub(:unpublish, fn id, _network ->
      send(test_pid, {:unpublished, id})
      :ok
    end)

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)

    # Started, and its first pass over, before the deployment exists: that pass would act
    # on the deployment outside any start.
    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now(10_000)

    # Routed, failed and still naming its previous container: the ingress invariant cuts
    # the route of a deployment like this one on every pass, unless a release holds it.
    deployment =
      insert(:deployment,
        tenant: insert(:tenant, slug: "acme"),
        app_template: insert(:app_template, slug: "blog"),
        domain: "blog.acme.test",
        status: :failed,
        external_id: "blog-old"
      )

    %{deployment: deployment}
  end

  # The first deploy runs `inside` in the process doing the deploy, then succeeds.
  defp deploy_running(inside) do
    calls = :counters.new(1, [])

    stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec ->
      :counters.add(calls, 1, 1)
      if :counters.get(calls, 1) == 1, do: inside.()
      {:ok, "blog-new"}
    end)
  end

  # Starts the deployment the way `entry` does, then runs the release it planned the way
  # the release queue would. Returns what the start returned.
  defp start_and_run(entry, deployment) do
    result = apply(Deployments, entry, [deployment])

    case result do
      {:ok, %Release{} = release} -> ReleaseRunner.run(release.id, owner: "start-runner")
      _not_planned -> :ok
    end

    result
  end

  for entry <- [:start_deployment, :recreate_deployment] do
    describe "#{entry}/1" do
      test "replaces the container while its release holds the deployment's lease", ctx do
        test_pid = self()

        deploy_running(fn ->
          leased? = MapSet.member?(Releases.leased_deployment_ids(), ctx.deployment.id)
          send(test_pid, {:leased?, leased?})
        end)

        result = start_and_run(unquote(entry), ctx.deployment)

        assert_received {:leased?, true}
        assert {:ok, %Release{plan: %{"kind" => "start"}} = release} = result
        assert Releases.get_release(release.id).status == :running
        assert Deployments.get_deployment!(ctx.deployment.id).external_id == "blog-new"
      end

      test "is left to its release by the reconciler's ingress invariant", ctx do
        deploy_running(fn -> :ok = Reconciler.sync_now(10_000) end)

        result = start_and_run(unquote(entry), ctx.deployment)

        refute_received {:unpublished, "blog-old"}
        assert {:ok, %Release{}} = result
      end

      test "is not acted on by another release planned while it runs", ctx do
        test_pid = self()

        deploy_running(fn ->
          {:ok, successor} =
            Deployments.reconverge_release(Deployments.get_deployment!(ctx.deployment.id))

          send(test_pid, {:successor, successor.id, ReleaseRunner.run(successor.id, owner: "b")})
        end)

        start_and_run(unquote(entry), ctx.deployment)

        assert_received {:successor, successor_id, {:snooze, _seconds}}

        # Once the start's runner has handed the lease back, the successor runs.
        assert ReleaseRunner.run(successor_id, owner: "b") == :ok
        assert Releases.get_release(successor_id).status == :running
      end
    end
  end

  test "a spec that cannot be built is refused before anything is planned", ctx do
    ctx.deployment.app_template
    |> Ecto.Changeset.change(required_env: ["API_KEY"])
    |> Repo.update!()

    assert {:error, {:missing_required_env, ["API_KEY"]}} =
             Deployments.start_deployment(Deployments.get_deployment!(ctx.deployment.id))

    assert Releases.driving_release(ctx.deployment.id) == nil
  end
end
