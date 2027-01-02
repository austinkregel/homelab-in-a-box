defmodule Homelab.Deployments.IngressPublishTest do
  @moduledoc """
  Which workloads may be attached to a route network, and on which network.

  `publish`/`unpublish` attach and detach the WORKLOAD. Two things that model has to get
  right:

    * a container in ANOTHER container's network namespace has no endpoint of its own,
      and the daemon rejects `/networks/<n>/connect` on it outright. Its route is served
      by its donor, which is multi-homed onto a route network at create time.
    * the network is not a constant. It is whatever the workload's
      `traefik.docker.network` label names, so it is passed rather than assumed.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    tenant = insert(:tenant)

    donor =
      insert(:deployment,
        tenant: tenant,
        app_template: insert(:app_template, name: "Gluetun", slug: "gluetun", ports: []),
        domain: nil,
        status: :running,
        external_id: "gluetun-1"
      )

    %{tenant: tenant, donor: donor}
  end

  # The running container's own label, which says where Traefik reaches it.
  defp labelled(id, network) do
    stub(Homelab.Mocks.Orchestrator, :get_service, fn ^id ->
      {:ok, %{id: id, labels: %{"traefik.docker.network" => network}}}
    end)
  end

  defp tunneled_child(tenant, donor) do
    insert(:deployment,
      tenant: tenant,
      app_template:
        insert(:app_template,
          name: "Sonarr",
          slug: "sonarr",
          exposure_mode: :public,
          ports: [%{"internal" => 8989, "role" => "web"}]
        ),
      domain: "sonarr.example.com",
      network_parent_id: donor.id,
      status: :running,
      external_id: "sonarr-1"
    )
  end

  test "a tunneled child is NEVER attached to a route network", ctx do
    # It is proxy-mode WITH a domain, so it looks ingress-published by every other
    # measure — but it has no endpoint to attach. The daemon answers 403 ("container
    # sharing network namespace with another container or host cannot be connected to
    # any other network"), which would fail the release's publish step and roll the
    # whole deploy back.
    child = tunneled_child(ctx.tenant, ctx.donor)

    # No orchestrator expectation: any call at all is a failure here.
    assert :ok = Deployments.publish_deployment(child)
    assert :ok = Deployments.unpublish_deployment(child)
  end

  # Its settings are saved and no deploy has given it a container of its own.
  test "one that is to leave its donor's network is not attached while it lives there", ctx do
    {:ok, left} =
      ctx.tenant
      |> tunneled_child(ctx.donor)
      |> Deployments.update_deployment(%{
        network_parent_id: nil,
        netns_parent_external_id: "gluetun-1"
      })

    network = "homelab_route_#{left.id}"
    labels = %{"traefik.docker.network" => network}

    in_network = fn container ->
      stub(Homelab.Mocks.Orchestrator, :get_service, fn "sonarr-1" ->
        {:ok, %{id: "sonarr-1", labels: labels, network_of: container}}
      end)
    end

    in_network.("gluetun-1")
    assert :ok = Deployments.publish_deployment(left)
    assert :ok = Deployments.unpublish_deployment(left)

    in_network.(nil)
    expect(Homelab.Mocks.Orchestrator, :publish, fn "sonarr-1", ^network -> :ok end)
    assert :ok = Deployments.publish_deployment(left)
  end

  test "an ordinary routed deployment IS attached, on its own route network", ctx do
    deployment =
      insert(:deployment,
        tenant: ctx.tenant,
        app_template: insert(:app_template, slug: "blog", exposure_mode: :public),
        domain: "blog.example.com",
        status: :running,
        external_id: "blog-1"
      )

    route_network = "homelab_route_#{deployment.id}"
    labelled("blog-1", route_network)

    Homelab.Mocks.Orchestrator
    |> expect(:publish, fn "blog-1", ^route_network -> :ok end)
    |> expect(:unpublish, fn "blog-1", ^route_network -> :ok end)

    assert :ok = Deployments.publish_deployment(deployment)
    assert :ok = Deployments.unpublish_deployment(deployment)
  end

  # Traefik resolves an app created before route networks existed on the system network,
  # which is what its label says: granting or cutting its route anywhere else changes
  # nothing for it.
  test "an app still on the system network is attached and detached there", ctx do
    deployment =
      insert(:deployment,
        tenant: ctx.tenant,
        app_template: insert(:app_template, slug: "old", exposure_mode: :public),
        domain: "old.example.com",
        status: :running,
        external_id: "old-1"
      )

    ingress = Homelab.Infrastructure.internal_network()
    labelled("old-1", ingress)

    Homelab.Mocks.Orchestrator
    |> expect(:publish, fn "old-1", ^ingress -> :ok end)
    |> expect(:unpublish, fn "old-1", ^ingress -> :ok end)

    assert :ok = Deployments.publish_deployment(deployment)
    assert :ok = Deployments.unpublish_deployment(deployment)
  end

  # A database with a TCP route: its clients hold connections open, and its space's
  # network, which an older one is reached on, is also how the space's apps reach it.
  test "a workload with TCP routes only is never detached", ctx do
    deployment =
      insert(:deployment,
        tenant: ctx.tenant,
        app_template: insert(:app_template, slug: "db", exposure_mode: :service),
        domain: nil,
        tcp_routes: [%{"host" => "db.example.com", "port" => 5432}],
        status: :stopped,
        external_id: "db-1"
      )

    for network <- ["homelab_route_#{deployment.id}", "homelab_tenant_#{ctx.tenant.slug}"] do
      labels = %{
        "traefik.docker.network" => network,
        "traefik.tcp.routers.db-example-com-5432.rule" => "HostSNI(`db.example.com`)"
      }

      # No orchestrator expectation: any call at all is a failure here.
      assert :ok = Deployments.unpublish_deployment(deployment, labels)
    end
  end

  test "severing a route leaves the workload's other networks alone", ctx do
    # A routed workload is multi-homed: its space's network plus its route network. Severing
    # its public route must not cut it off from its own datastores.
    deployment =
      insert(:deployment,
        tenant: ctx.tenant,
        app_template: insert(:app_template, slug: "app2", exposure_mode: :public),
        domain: "app2.example.com",
        status: :running,
        external_id: "app2-1"
      )

    route_network = "homelab_route_#{deployment.id}"
    labelled("app2-1", route_network)

    # Any other network is a function clause error.
    expect(Homelab.Mocks.Orchestrator, :unpublish, fn "app2-1", ^route_network -> :ok end)

    assert :ok = Deployments.unpublish_deployment(deployment)
  end

  test "a domainless donor carrying a child's route IS attached", ctx do
    _child = tunneled_child(ctx.tenant, ctx.donor)
    route_network = "homelab_route_#{ctx.donor.id}"
    labelled("gluetun-1", route_network)

    expect(Homelab.Mocks.Orchestrator, :publish, fn "gluetun-1", ^route_network -> :ok end)

    assert Deployments.carries_child_routes?(ctx.donor)
    assert :ok = Deployments.ensure_ingress_membership(ctx.donor)
  end

  test "a donor with no routed children stays single-homed", ctx do
    # `SpecBuilder` hands this donor `bridge_networks: []`, so there is no endpoint to
    # keep, and no route network to attach it to.
    insert(:deployment,
      tenant: ctx.tenant,
      app_template: insert(:app_template, slug: "qbit", exposure_mode: :service, ports: []),
      domain: nil,
      network_parent_id: ctx.donor.id,
      status: :running,
      external_id: "qbit-1"
    )

    refute Deployments.carries_child_routes?(ctx.donor)
    assert :ok = Deployments.ensure_ingress_membership(ctx.donor)
  end

  test "a release still publishes no ingress for a domainless donor", ctx do
    # The donor's membership is `SpecBuilder`'s to grant at container-create time; the
    # release step is keyed on a name of the deployment's own.
    _child = tunneled_child(ctx.tenant, ctx.donor)

    assert :ok = Deployments.publish_deployment(ctx.donor)
  end

  # `cardinality/1` over a `jsonb[]` column is a raw fragment, so this exercises the SQL
  # itself -- a malformed one would otherwise surface only when the proxy next syncs.
  describe "list_tcp_routed/0" do
    test "finds only deployments carrying a TCP route", ctx do
      routed =
        insert(:deployment,
          tenant: ctx.tenant,
          tcp_routes: [%{"host" => "db.example.com", "port" => 5432}]
        )

      _plain = insert(:deployment, tenant: ctx.tenant, tcp_routes: [])

      ids = Deployments.list_tcp_routed() |> Enum.map(& &1.id)

      assert routed.id in ids
      assert length(ids) == 1
    end

    test "preloads the tenant the network name is derived from", ctx do
      insert(:deployment,
        tenant: ctx.tenant,
        tcp_routes: [%{"host" => "db.example.com", "port" => 5432}]
      )

      [deployment] = Deployments.list_tcp_routed()

      assert deployment.tenant.slug == ctx.tenant.slug
    end
  end
end
