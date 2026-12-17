defmodule Homelab.Deployments.NetnsStoppedChildTest do
  @moduledoc """
  A child of a network-namespace stack that the operator stopped stays stopped through
  every stack release, and joins the donor's namespace as it is then when the operator
  starts it.

  Real releases drive the real `DockerEngine` against `Homelab.Test.NetnsDaemon`.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Netns, ReleaseRunner, Releases}
  alias Homelab.Test.NetnsDaemon

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)

    previous =
      for key <- [
            :orchestrator,
            :docker_client,
            :ingress_proxy_ensurer,
            :await_health_interval_ms
          ],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerEngine)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:homelab, key, v)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)

    tenant = insert(:tenant, slug: "media")

    donor =
      insert(:deployment,
        tenant: tenant,
        app_template:
          template("vpn",
            image: "vpn:1",
            netns_donor_kind: "gluetun",
            health_check: %{"command" => "true"}
          ),
        domain: nil,
        status: :pending
      )

    children =
      for slug <- ["sonarr", "radarr"] do
        insert(:deployment,
          tenant: tenant,
          app_template: template(slug, image: "#{slug}:1"),
          domain: nil,
          network_parent_id: donor.id,
          status: :pending
        )
      end

    %{daemon: daemon, tenant: tenant, donor: donor, children: children}
  end

  defp template(slug, attrs) do
    insert(
      :app_template,
      Keyword.merge(
        [
          slug: slug,
          image_origin: :registry,
          exposure_mode: :service,
          required_env: [],
          default_env: %{},
          volumes: [],
          ports: [],
          health_check: %{},
          resource_limits: %{}
        ],
        attrs
      )
    )
  end

  defp run_stack(donor) do
    {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(donor.id))
    run(release)
  end

  defp run(release) do
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  # Runs whatever release is now driving `deployment_id`, the way the release queue would.
  defp run_driving_release(deployment_id) do
    deployment_id
    |> Releases.active_release_driving()
    |> run()
  end

  # The stack brought up from nothing, then radarr stopped by the operator.
  defp up_with_radarr_stopped(ctx) do
    assert run_stack(ctx.donor).status == :running
    [_sonarr, radarr] = ctx.children
    radarr_container = Deployments.get_deployment!(radarr.id).external_id

    assert {:ok, _} = Deployments.stop_deployment(Deployments.get_deployment!(radarr.id))
    refute Enum.any?(NetnsDaemon.containers(ctx.daemon), &(&1.id == radarr_container))

    %{donor_before: Deployments.get_deployment!(ctx.donor.id).external_id}
  end

  defp container_of(daemon, deployment_id) do
    Enum.filter(NetnsDaemon.containers(daemon), &(&1.deployment_id == to_string(deployment_id)))
  end

  # The stopped child has no container and its row still says the operator stopped it.
  defp assert_left_stopped(daemon, child) do
    row = Deployments.get_deployment!(child.id)
    assert {row.status, row.external_id, row.stop_reason} == {:stopped, nil, :operator}
    assert container_of(daemon, child.id) == []
  end

  # Every running member is in the donor's live namespace, and the donor was replaced.
  defp assert_running_members_serving(ctx, members) do
    donor = Deployments.get_deployment!(ctx.donor.id)
    assert donor.external_id != ctx.donor_before
    assert NetnsDaemon.connected?(ctx.daemon, donor.external_id)

    for member <- members do
      row = Deployments.get_deployment!(member.id)
      assert NetnsDaemon.connected?(ctx.daemon, row.external_id)
      assert row.netns_parent_external_id == donor.external_id
    end

    assert NetnsDaemon.overlap(ctx.daemon) == []
  end

  describe "a child the operator stopped" do
    setup :up_with_radarr_stopped

    test "stays stopped through a config save's stack release", ctx do
      [sonarr, radarr] = ctx.children

      {:ok, release} =
        Deployments.redeploy_netns_stack(Deployments.get_deployment!(sonarr.id),
          plan: %{"kind" => "reconfigure"}
        )

      assert run(release).status == :running
      assert_left_stopped(ctx.daemon, radarr)
      assert_running_members_serving(ctx, [sonarr])
    end

    test "stays stopped through Redeploy on the donor", ctx do
      [sonarr, radarr] = ctx.children

      {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(ctx.donor.id))

      assert run(release).status == :running
      assert_left_stopped(ctx.daemon, radarr)
      assert_running_members_serving(ctx, [sonarr])
    end

    test "stays stopped through Redeploy on that child", ctx do
      [sonarr, radarr] = ctx.children

      {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(radarr.id))

      assert run(release).status == :running
      assert_left_stopped(ctx.daemon, radarr)
      assert_running_members_serving(ctx, [sonarr])
    end

    test "stays stopped when a sibling is added", ctx do
      [sonarr, radarr] = ctx.children

      assert {:ok, %{deployment: lidarr, release: release}} =
               Deployments.create_and_deploy_release(%{
                 tenant_id: ctx.tenant.id,
                 app_template_id: template("lidarr", image: "lidarr:1").id,
                 network_parent_id: ctx.donor.id,
                 env_overrides: %{}
               })

      assert run(release).status == :running
      assert_left_stopped(ctx.daemon, radarr)
      assert_running_members_serving(ctx, [sonarr, lidarr])
    end

    test "stays stopped when the donor is started", ctx do
      [sonarr, radarr] = ctx.children
      {:ok, donor} = Deployments.update_status(ctx.donor, :failed, error: "unhealthy")

      assert {:ok, _} = Deployments.start_deployment(donor)

      assert run_driving_release(donor.id).status == :running
      assert_left_stopped(ctx.daemon, radarr)
      assert_running_members_serving(ctx, [sonarr])
    end

    test "is not stale once the donor it was pinned to is replaced", ctx do
      [_sonarr, radarr] = ctx.children
      {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(ctx.donor.id))
      assert run(release).status == :running

      radarr = Deployments.get_deployment!(radarr.id)
      donor = Deployments.get_deployment!(ctx.donor.id)
      assert radarr.netns_parent_external_id == ctx.donor_before

      refute Netns.stale?(radarr, donor)
      assert Netns.stale_children() == []
    end

    test "joins the donor's namespace as it is now when the operator starts it", ctx do
      [_sonarr, radarr] = ctx.children
      {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(ctx.donor.id))
      assert run(release).status == :running

      {:ok, started} = Deployments.start_deployment(Deployments.get_deployment!(radarr.id))
      assert run(started).status == :running

      donor = Deployments.get_deployment!(ctx.donor.id)
      radarr = Deployments.get_deployment!(radarr.id)
      assert radarr.stop_reason == nil
      assert radarr.netns_parent_external_id == donor.external_id
      assert Netns.stale_children() == []
      assert NetnsDaemon.connected?(ctx.daemon, radarr.external_id)
      assert NetnsDaemon.overlap(ctx.daemon) == []
    end

    test "is in the next stack release once the operator has started it", ctx do
      [sonarr, radarr] = ctx.children
      {:ok, started} = Deployments.start_deployment(Deployments.get_deployment!(radarr.id))
      assert run(started).status == :running

      {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(ctx.donor.id))

      assert run(release).status == :running
      assert_running_members_serving(ctx, [sonarr, radarr])
    end
  end

  describe "a child whose first deploy was rolled back" do
    test "is in the next stack release", ctx do
      [sonarr, radarr] = ctx.children

      NetnsDaemon.plan(ctx.daemon, radarr.id, %{
        start: {:error, {:http_error, 500, %{"message" => "port is already allocated"}}}
      })

      assert run_stack(ctx.donor).status == :rolled_back

      # Its container was created and proven, then removed by the rollback: the row reads
      # stopped with no container, as an operator's stop does, but no one stopped it.
      rolled_back = Deployments.get_deployment!(sonarr.id)
      assert {rolled_back.status, rolled_back.external_id} == {:stopped, nil}
      refute Deployment.operator_stopped?(rolled_back)

      assert run_stack(ctx.donor).status == :running

      donor = Deployments.get_deployment!(ctx.donor.id)

      for child <- [sonarr, radarr] do
        row = Deployments.get_deployment!(child.id)
        assert NetnsDaemon.connected?(ctx.daemon, row.external_id)
        assert row.netns_parent_external_id == donor.external_id
      end
    end
  end

  describe "the operator's stop mark" do
    test "is set by a stop and cleared by any write that gives the row a container or another status",
         ctx do
      [sonarr, _radarr] = ctx.children
      assert run_stack(ctx.donor).status == :running

      {:ok, stopped} = Deployments.stop_deployment(Deployments.get_deployment!(sonarr.id))
      assert stopped.stop_reason == :operator

      # A listener's stop event on a row that is already stopped keeps the mark.
      assert {:noop, _} = Deployments.transition_status(stopped, :stopped, [:running])
      assert Deployments.get_deployment!(sonarr.id).stop_reason == :operator

      {:ok, failed} = Deployments.update_status(stopped, :failed, error: "boom")
      assert failed.stop_reason == nil

      {:ok, stopped} = Deployments.stop_deployment(failed)
      Deployments.record_external_id(stopped, "c-new")
      assert Deployments.get_deployment!(sonarr.id).stop_reason == nil

      {:ok, stopped} = Deployments.stop_deployment(Deployments.get_deployment!(sonarr.id))

      {:ok, _} =
        Deployments.transition_status(stopped, :deploying, [:stopped], external_id: "c-2")

      assert Deployments.get_deployment!(sonarr.id).stop_reason == nil
    end
  end
end
