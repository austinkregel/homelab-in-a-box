defmodule Homelab.Deployments.NetnsDonorHealthReleaseTest do
  @moduledoc """
  A release of a VPN donor with a declared healthcheck that reports unhealthy before it
  reports healthy, as a gluetun donor does while its tunnel comes up.

  Real releases drive the real `DockerEngine` against `Homelab.Test.NetnsDaemon`, which
  reports a planned sequence of health statuses for a new container and models what a
  child loses when its donor stops or goes.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Netns, ReleaseRunner, Releases}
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
            :await_health_interval_ms,
            :await_health_timeout_ms
          ],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerEngine)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    # A container still not healthy at this deadline has failed.
    Application.put_env(:homelab, :await_health_timeout_ms, 200)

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
          template("gluetun",
            image: "gluetun:1",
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

    %{daemon: daemon, donor: donor, children: children}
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
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  # Every member runs in the donor's live namespace, each child's row names the donor it
  # joined, and only the stack's own containers are on the host.
  defp assert_stack_serving(ctx) do
    ids =
      for d <- [ctx.donor | ctx.children] do
        row = Deployments.get_deployment!(d.id)
        assert Enum.any?(NetnsDaemon.containers(ctx.daemon), &(&1.id == row.external_id))
        row.external_id
      end

    [donor_id | child_ids] = ids

    for id <- ids do
      assert NetnsDaemon.connected?(ctx.daemon, id),
             "#{id} is not in a live namespace: #{inspect(NetnsDaemon.containers(ctx.daemon))}"
    end

    for child <- ctx.children,
        do: assert(Deployments.get_deployment!(child.id).netns_parent_external_id == donor_id)

    assert Enum.sort(Enum.map(NetnsDaemon.containers(ctx.daemon), & &1.id)) == Enum.sort(ids)
    assert Netns.stale_children() == []
    %{donor: donor_id, children: child_ids}
  end

  test "a first deploy whose donor is unhealthy before it is healthy brings the stack up",
       ctx do
    NetnsDaemon.plan(ctx.daemon, ctx.donor.id, %{health: ["starting", "unhealthy", "healthy"]})

    assert %{status: :running} = run_stack(ctx.donor)
    assert_stack_serving(ctx)
  end

  test "a redeploy whose new donor is unhealthy before it is healthy replaces the stack", ctx do
    assert %{status: :running} = run_stack(ctx.donor)
    before = assert_stack_serving(ctx)

    NetnsDaemon.plan(ctx.daemon, ctx.donor.id, %{health: ["starting", "unhealthy", "healthy"]})

    assert %{status: :running} = release = run_stack(ctx.donor)
    after_redeploy = assert_stack_serving(ctx)

    assert after_redeploy.donor != before.donor,
           "the release settled #{release.status}: #{inspect(release.error_message)}"
  end

  test "a redeploy whose new donor is still unhealthy at the deadline gives the stack back",
       ctx do
    assert %{status: :running} = run_stack(ctx.donor)
    before = assert_stack_serving(ctx)

    NetnsDaemon.plan(ctx.daemon, ctx.donor.id, %{health: ["starting", "unhealthy"]})

    release = run_stack(ctx.donor)
    assert release.status == :rolled_back
    assert release.error_message =~ "unhealthy"

    # The previous donor and children, running again in the donor's namespace.
    assert assert_stack_serving(ctx) == before
  end
end
