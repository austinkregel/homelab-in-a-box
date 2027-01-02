defmodule Homelab.Deployments.NetnsTest do
  @moduledoc """
  Sharing one network namespace between deployments — `network_mode: service:gluetun`.

  Every rule here exists because the failure it prevents is SILENT: the daemon rejects
  some of these with a message naming a flag the operator never typed, and simply does
  the wrong thing with the rest. A tunneled app that comes up outside the tunnel reports
  a successful deploy and leaks from the first second.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Netns, ReleaseFacts, SpecBuilder}
  alias Homelab.Deployments.ReleaseSteps.{EnsureIngressProxy, PublishIngress}
  alias Homelab.Repo

  # The step is always planned; the question a topology answers is whether it will act.
  defp skips?(handler, deployment) do
    facts = ReleaseFacts.build(Deployments.get_deployment!(deployment.id))
    match?({:skip, _reason}, handler.skip?(%{resource_handle: %{}}, %{facts: facts}))
  end

  setup do
    tenant = insert(:tenant)

    donor_template =
      insert(:app_template,
        name: "Gluetun",
        slug: "gluetun",
        ports: [%{"internal" => 8000, "role" => "other"}],
        netns_donor_kind: "gluetun",
        exposure_mode: :service
      )

    donor =
      insert(:deployment,
        tenant: tenant,
        app_template: donor_template,
        domain: nil,
        status: :running,
        external_id: "gluetun-container-1"
      )

    %{tenant: tenant, donor: donor}
  end

  defp child_attrs(tenant, donor, overrides \\ %{}) do
    template =
      insert(:app_template,
        name: "Sonarr #{System.unique_integer([:positive])}",
        slug: "sonarr-#{System.unique_integer([:positive])}",
        ports: [%{"internal" => 8989, "role" => "web"}],
        exposure_mode: :public
      )

    Map.merge(
      %{
        tenant_id: tenant.id,
        app_template_id: template.id,
        network_parent_id: donor.id,
        domain: "sonarr.example.com"
      },
      overrides
    )
  end

  describe "what a child gives up" do
    test "host ports are refused — it has none of its own to bind", ctx do
      attrs = child_attrs(ctx.tenant, ctx.donor, %{exposure_mode_override: "host"})

      assert {:error, changeset} = Deployments.create_deployment(attrs)
      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "no ports of its own"
    end

    test "host networking is refused — a container has ONE network namespace", ctx do
      attrs = child_attrs(ctx.tenant, ctx.donor, %{exposure_mode_override: "host_network"})

      assert {:error, changeset} = Deployments.create_deployment(attrs)
      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "one network namespace"
    end

    test "network aliases are refused — there is no endpoint to register a name on", ctx do
      attrs = child_attrs(ctx.tenant, ctx.donor, %{network_aliases_override: ["sonarr"]})

      assert {:error, changeset} = Deployments.create_deployment(attrs)
      assert %{network_aliases_override: [message]} = errors_on(changeset)
      assert message =~ "no network endpoint"
    end
  end

  describe "structural rules" do
    test "the donor must be in the same space", ctx do
      other_tenant = insert(:tenant)
      attrs = child_attrs(other_tenant, ctx.donor)

      assert {:error, changeset} = Deployments.create_deployment(attrs)
      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "same space"
    end

    test "chains are refused — one donor, N children, no grandchildren", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      attrs = child_attrs(ctx.tenant, child, %{domain: "grandchild.example.com"})

      assert {:error, changeset} = Deployments.create_deployment(attrs)
      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "chains are not supported"
    end

    test "a deployment cannot route through itself", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      assert {:error, changeset} =
               Deployments.update_deployment(child, %{network_parent_id: child.id})

      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "itself"
    end

    test "a donor that is itself host-networked has no namespace to share", ctx do
      host_template = insert(:app_template, slug: "hass", exposure_mode: :host_network)

      host_donor =
        insert(:deployment,
          tenant: ctx.tenant,
          app_template: host_template,
          domain: nil,
          exposure_mode_override: "host_network"
        )

      assert {:error, changeset} =
               Deployments.create_deployment(child_attrs(ctx.tenant, host_donor))

      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "host networking"
    end

    test "Docker Swarm is refused where the choice is made", ctx do
      previous = Application.get_env(:homelab, :orchestrator)
      Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerSwarm)
      on_exit(fn -> Application.put_env(:homelab, :orchestrator, previous) end)

      assert {:error, changeset} =
               Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "Docker Engine"
    end
  end

  # Children of one donor share a single localhost. Two apps both on 8080 is not a
  # preference conflict: the second to start fails to bind, and which one that is
  # depends on scheduling — so the stack works until it does not.
  describe "sibling port collisions" do
    test "two children cannot claim the same port", ctx do
      {:ok, _first} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      colliding =
        insert(:app_template,
          name: "Radarr",
          slug: "radarr",
          ports: [%{"internal" => 8989, "role" => "web"}]
        )

      attrs =
        child_attrs(ctx.tenant, ctx.donor, %{
          app_template_id: colliding.id,
          domain: "radarr.example.com"
        })

      assert {:error, changeset} = Deployments.create_deployment(attrs)
      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "8989"
    end

    test "a child cannot claim a port the DONOR already listens on", ctx do
      # gluetun's control server is on 8000 and is in the same namespace.
      colliding = insert(:app_template, slug: "ctl", ports: [%{"internal" => 8000}])

      attrs =
        child_attrs(ctx.tenant, ctx.donor, %{
          app_template_id: colliding.id,
          domain: "ctl.example.com"
        })

      assert {:error, changeset} = Deployments.create_deployment(attrs)
      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "8000"
    end

    test "distinct ports are fine", ctx do
      {:ok, _first} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      radarr =
        insert(:app_template, name: "Radarr", slug: "radarr", ports: [%{"internal" => 7878}])

      attrs =
        child_attrs(ctx.tenant, ctx.donor, %{
          app_template_id: radarr.id,
          domain: "radarr.example.com"
        })

      assert {:ok, _second} = Deployments.create_deployment(attrs)
    end
  end

  describe "the spec a child produces" do
    setup ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))
      Map.put(ctx, :child, Deployments.get_deployment!(child.id))
    end

    test "joins the donor's namespace by CONTAINER id", ctx do
      assert {:ok, spec} = SpecBuilder.build(ctx.child)

      assert spec.network == "container:gluetun-container-1"
      assert spec.netns_child == true
      refute spec.network =~ "homelab_tenant_"
    end

    test "publishes nothing and registers no name — the daemon rejects both here", ctx do
      assert {:ok, spec} = SpecBuilder.build(ctx.child)

      assert spec.ports == []
      assert spec.network_aliases == []
      assert spec.bridge_networks == []
      assert spec.routing_networks == []
    end

    test "emits NO Traefik labels of its own — it has no endpoint to resolve to", ctx do
      assert {:ok, spec} = SpecBuilder.build(ctx.child)

      refute Map.has_key?(spec.labels, "traefik.enable")
    end

    test "refuses to build while the donor has no container", ctx do
      # A create naming a container id that does not exist yields a container the daemon
      # will never start, with an error pointing at the wrong thing.
      {:ok, _} = Deployments.update_deployment(ctx.donor, %{external_id: nil, status: :pending})

      assert {:error, {:netns_donor_not_running, _id}} =
               SpecBuilder.build(Deployments.get_deployment!(ctx.child.id))
    end
  end

  describe "the spec the DONOR produces" do
    setup ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))
      Map.put(ctx, :child, child)
    end

    test "carries its routed children's Traefik labels", ctx do
      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(ctx.donor.id))

      assert spec.labels["traefik.enable"] == "true"

      assert spec.labels["traefik.http.routers.sonarr-example-com.rule"] ==
               "Host(`sonarr.example.com`)"

      # The child's PORT, resolved against the donor's address.
      assert spec.labels["traefik.http.services.sonarr-example-com.loadbalancer.server.port"] ==
               "8989"
    end

    test "is multi-homed onto its route network so Traefik can actually reach it", ctx do
      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(ctx.donor.id))

      route_network = "homelab_route_#{ctx.donor.id}"
      assert spec.bridge_networks == [route_network]
      assert spec.labels["traefik.docker.network"] == route_network
      refute inspect(spec, limit: :infinity) =~ Homelab.Infrastructure.internal_network()
    end

    test "a donor with no ROUTED children is on no route network", ctx do
      {:ok, _} = Deployments.update_deployment(ctx.child, %{domain: nil})

      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(ctx.donor.id))

      assert spec.bridge_networks == []
      refute Map.has_key?(spec.labels, "traefik.enable")
    end

    # The case this whole feature started from: a database behind the tunnel. The child
    # has no endpoint, so its TCP router is built onto the donor exactly as an HTTP one
    # is, resolving the child's port against the donor's address.
    test "carries a TCP-only child's router over the same route network", ctx do
      {:ok, _} =
        Deployments.update_deployment(ctx.child, %{
          domain: nil,
          tcp_routes: [%{"host" => "postgres-media.example.com", "port" => 5432}]
        })

      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(ctx.donor.id))

      assert spec.labels["traefik.tcp.routers.postgres-media-example-com-5432.rule"] ==
               "HostSNI(`postgres-media.example.com`)"

      assert spec.labels[
               "traefik.tcp.services.postgres-media-example-com-5432.loadbalancer.server.port"
             ] == "5432"

      route_network = "homelab_route_#{ctx.donor.id}"
      assert spec.bridge_networks == [route_network]
      assert spec.labels["traefik.docker.network"] == route_network
    end
  end

  # The most common way this arrangement fails, and the one with no error anywhere:
  # gluetun's kill-switch drops traffic to a port it was not told about, so Traefik
  # returns 502 and neither container logs a thing.
  describe "derived gluetun firewall env" do
    test "opens every child's port", ctx do
      {:ok, _child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(ctx.donor.id))

      assert spec.env["FIREWALL_INPUT_PORTS"] == "8989"
    end

    # Traefik's request comes from the donor's route network, and the space's containers
    # are on the other: the kill-switch drops a reply to any subnet not named.
    test "lets replies back to the space's network and the donor's route network", ctx do
      {:ok, _child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      subnets = %{
        "homelab_tenant_#{ctx.tenant.slug}" => "192.0.2.0/27",
        "homelab_route_#{ctx.donor.id}" => "198.51.100.0/27",
        Homelab.Infrastructure.internal_network() => "203.0.113.0/27"
      }

      Process.put(:docker_client, Homelab.Mocks.DockerClient)

      Mox.stub(Homelab.Mocks.DockerClient, :get, fn "/networks/" <> name, _opts ->
        {:ok, %{"Name" => name, "IPAM" => %{"Config" => [%{"Subnet" => subnets[name]}]}}}
      end)

      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(ctx.donor.id))
      assert spec.env["FIREWALL_OUTBOUND_SUBNETS"] == "192.0.2.0/27,198.51.100.0/27"
    end

    test "an operator's own value always wins", ctx do
      {:ok, _child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, donor} =
        Deployments.update_deployment(ctx.donor, %{
          env: %{"FIREWALL_INPUT_PORTS" => "9999"}
        })

      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(donor.id))
      assert spec.env["FIREWALL_INPUT_PORTS"] == "9999"
    end

    test "nothing is derived for a donor with no children, or a non-gluetun one", ctx do
      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(ctx.donor.id))
      refute Map.has_key?(spec.env, "FIREWALL_INPUT_PORTS")

      plain = insert(:app_template, slug: "plain-donor", netns_donor_kind: nil)

      plain_donor =
        insert(:deployment,
          tenant: ctx.tenant,
          app_template: plain,
          domain: nil,
          external_id: "plain-1",
          status: :running
        )

      {:ok, _} = Deployments.create_deployment(child_attrs(ctx.tenant, plain_donor))

      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(plain_donor.id))
      refute Map.has_key?(spec.env, "FIREWALL_INPUT_PORTS")
    end
  end

  describe "staleness" do
    setup ctx do
      {:ok, child} =
        Deployments.create_deployment(
          child_attrs(ctx.tenant, ctx.donor, %{
            status: :running,
            external_id: "sonarr-1",
            netns_parent_external_id: "gluetun-container-1"
          })
        )

      Map.put(ctx, :child, child)
    end

    test "a child matching its donor's current container is not stale", ctx do
      refute Netns.stale?(ctx.child, ctx.donor)
      assert Netns.stale_children() == []
    end

    test "re-creating the donor makes every child unstartable", ctx do
      # The child's NetworkMode still names the OLD container. Docker refuses to start
      # it at all, and nothing about the child's own row looks wrong.
      {:ok, donor} =
        Deployments.update_deployment(ctx.donor, %{external_id: "gluetun-container-2"})

      assert Netns.stale?(ctx.child, donor)
      assert [stale] = Netns.stale_children()
      assert stale.id == ctx.child.id
    end

    test "a child that has never been deployed is not stale", ctx do
      {:ok, child} = Deployments.update_deployment(ctx.child, %{netns_parent_external_id: nil})

      refute Netns.stale?(child, ctx.donor)
    end

    test "a container created on its own is no longer recorded in the donor's network", ctx do
      in_donor = %{netns_child: true, network: "container:gluetun-container-2"}
      assert :ok = Deployments.record_netns_parent(ctx.child, in_donor)
      child = Deployments.get_deployment!(ctx.child.id)
      assert child.netns_parent_external_id == "gluetun-container-2"

      assert :ok = Deployments.record_netns_parent(child, %{network: "homelab_tenant_media"})
      assert Deployments.get_deployment!(child.id).netns_parent_external_id == nil
    end
  end

  # Each of these guards was written, documented, and then reached past by the code that
  # was supposed to feed it — so it silently answered "fine" forever. They are the same
  # class of bug the guards themselves exist to prevent.
  describe "guards that were reaching past their own source of truth" do
    test "declared_ports honours ports_override, not just the template", ctx do
      # Read off the template directly, a port corrected in the Ports tab was invisible:
      # the donor's firewall was opened for the ORIGINAL port and the readiness check,
      # reading the same stale list, agreed the route was fine.
      {:ok, child} =
        Deployments.create_deployment(
          child_attrs(ctx.tenant, ctx.donor, %{
            ports_override: [%{"internal" => 9999, "role" => "web"}]
          })
        )

      assert 9999 in Netns.declared_ports(Deployments.get_deployment!(child.id))
      refute 8989 in Netns.declared_ports(Deployments.get_deployment!(child.id))
    end

    test "the derived firewall rule follows the override too", ctx do
      {:ok, _child} =
        Deployments.create_deployment(
          child_attrs(ctx.tenant, ctx.donor, %{
            ports_override: [%{"internal" => 9999, "role" => "web"}]
          })
        )

      assert {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(ctx.donor.id))
      assert spec.env["FIREWALL_INPUT_PORTS"] == "9999"
    end

    test "host modes are refused even when exposure lives on the TEMPLATE", ctx do
      # Adoption writes exposure to the template and leaves the override nil, so a guard
      # reading only the override was blind for exactly the deployments most likely to be
      # host-mode.
      host_template =
        insert(:app_template,
          slug: "adopted-#{System.unique_integer([:positive])}",
          exposure_mode: :host,
          ports: [%{"internal" => 7777}]
        )

      attrs =
        child_attrs(ctx.tenant, ctx.donor, %{
          app_template_id: host_template.id,
          domain: "adopted.example.com"
        })

      assert {:error, changeset} = Deployments.create_deployment(attrs)
      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "no ports of its own"
    end

    test "a host-networked donor is refused even when that lives on its template", ctx do
      host_template = insert(:app_template, slug: "hass-tpl", exposure_mode: :host_network)

      host_donor =
        insert(:deployment,
          tenant: ctx.tenant,
          app_template: host_template,
          domain: nil,
          exposure_mode_override: nil
        )

      assert {:error, changeset} =
               Deployments.create_deployment(child_attrs(ctx.tenant, host_donor))

      assert %{network_parent_id: [message]} = errors_on(changeset)
      assert message =~ "host networking"
    end
  end

  describe "teardown protection" do
    setup ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))
      Map.put(ctx, :child, child)
    end

    test "a donor with children cannot be deleted", ctx do
      # Detaching them silently would put a VPN'd app back on the tenant network, which
      # is the one outcome the whole arrangement exists to prevent.
      assert {:error, {:netns_donor_in_use, ids}} = Deployments.delete_deployment(ctx.donor)
      assert ctx.child.id in ids
      assert Repo.get(Homelab.Deployments.Deployment, ctx.donor.id)
    end

    test "destroy is refused for the same reason", ctx do
      assert {:error, {:netns_donor_in_use, _ids}} = Deployments.destroy_deployment(ctx.donor)
    end

    test "removing the last child releases the donor", ctx do
      assert {:ok, _} = Deployments.delete_deployment(ctx.child)
      assert {:ok, _} = Deployments.delete_deployment(ctx.donor)
    end
  end

  describe "release ordering" do
    # A donor this release brings up for the first time. A donor that already has a
    # container is replaced with its whole stack instead: see NetnsStackSwapTest.
    test "a child's release deploys its donor first", ctx do
      {:ok, _} = Deployments.update_deployment(ctx.donor, %{external_id: nil, status: :pending})
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, release} = Deployments.deploy_release(Deployments.get_deployment!(child.id))
      release = Repo.preload(release, :steps)

      steps = Enum.sort_by(release.steps, & &1.position)
      types = Enum.map(steps, & &1.type)

      # The donor is the first CONTAINER. `:ensure_ingress_proxy` may precede it for a
      # routed release — it creates nothing, and the ordering claim here is about which
      # workload is built first.
      assert Enum.find_index(types, &(&1 in [:dependency_container, :app_container])) ==
               Enum.find_index(types, &(&1 == :dependency_container))

      assert Enum.find(steps, &(&1.type == :dependency_container)).resource_handle == %{
               "deployment_id" => ctx.donor.id
             }

      # ...and only then the child itself.
      assert Enum.find_index(types, &(&1 == :app_container)) >
               Enum.find_index(types, &(&1 == :dependency_container))
    end

    # The compose shape `netns_donor_companions/1`'s own comment names: a bundle where
    # gluetun is BOTH the namespace donor and an explicit companion. The comment claimed
    # the set was de-duplicated "because planning it twice would deploy it twice"; no
    # dedup existed anywhere on the path, so the donor got two `:dependency_container`
    # steps. Both write `external_id`, so only the second is compensatable and the first
    # container is orphaned.
    #
    # Fixed at the root rather than at a call site, so the invariant the comment asserts
    # is actually enforced for every caller — `deploy_wizard_live.ex` reaches this
    # directly with an explicit companion list.
    test "a donor that is also an explicit companion is planned once", ctx do
      {:ok, _} = Deployments.update_deployment(ctx.donor, %{external_id: nil, status: :pending})
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, release} =
        Deployments.deploy_release(Deployments.get_deployment!(child.id), [
          Deployments.get_deployment!(ctx.donor.id)
        ])

      release = Repo.preload(release, :steps)
      donor_handle = %{"deployment_id" => ctx.donor.id}

      assert Enum.count(
               release.steps,
               &(&1.type == :dependency_container and &1.resource_handle == donor_handle)
             ) == 1

      assert Enum.count(
               release.steps,
               &(&1.type == :await_health and &1.resource_handle == donor_handle)
             ) == 1
    end

    test "a stack redeploy re-creates the donor and then every child", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(child.id))
      release = Repo.preload(release, :steps)

      steps = Enum.sort_by(release.steps, & &1.position)
      types = Enum.map(steps, & &1.type)

      # The release is driven from the DONOR — it is what gets a new container id, and
      # it is the first CONTAINER in the plan. `:ensure_ingress_proxy` precedes it (the
      # child is routed, so the donor is), and creates nothing.
      assert release.deployment_id == ctx.donor.id

      assert Enum.find_index(types, &(&1 in [:app_container, :netns_child_container])) ==
               Enum.find_index(types, &(&1 == :app_container))

      child_step = Enum.find(steps, &(&1.type == :netns_child_container))
      assert child_step.resource_handle == %{"deployment_id" => child.id}
      assert child_step.position > Enum.find(steps, &(&1.type == :app_container)).position
    end

    test "a stack redeploy lays its steps out in stage order", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(ctx.donor.id))
      steps = release |> Repo.preload(:steps) |> Map.fetch!(:steps) |> Enum.sort_by(& &1.position)

      assert Enum.map(steps, &{&1.stage, &1.type}) == [
               {:prepare, :ensure_ingress_proxy},
               {:prepare, :provision_credentials},
               {:prepare, :pull_image},
               {:prepare, :pull_image},
               {:prepare, :ensure_route_network},
               {:prepare, :ensure_route_network},
               {:workload, :set_aside_stack},
               {:workload, :app_container},
               {:workload, :await_health},
               {:workload, :ensure_databases},
               {:namespace, :netns_child_container},
               {:namespace, :await_health},
               {:namespace, :ensure_databases},
               {:namespace, :remove_previous_stack},
               {:naming, :sync_domain},
               {:naming, :publish_dns},
               {:naming, :sync_domain},
               {:naming, :publish_dns},
               {:reachability, :publish_ingress},
               {:verification, :verify_public_url},
               {:verification, :verify_public_url}
             ]

      # Every member's image, the donor's first.
      assert steps |> Enum.filter(&(&1.type == :pull_image)) |> Enum.map(& &1.resource_handle) ==
               [%{"deployment_id" => ctx.donor.id}, %{"deployment_id" => child.id}]

      # The members the stack sets aside, in the order they are deployed.
      assert Enum.find(steps, &(&1.type == :set_aside_stack)).resource_handle ==
               %{"deployment_ids" => [ctx.donor.id, child.id]}
    end

    # A stack release is anchored on the DONOR, so its `:workload` `ensure_databases`
    # targets gluetun — not a datastore, so it skips, correctly and uselessly. Without a
    # step naming the CHILD, a Postgres in a media stack declared `HOMELAB_DATABASES`,
    # deployed green every time, and never got a database: nothing in the release ever
    # read the declaration.
    test "a child datastore gets a step that names it, not just the donor", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(ctx.donor.id))
      steps = release |> Repo.preload(:steps) |> Map.fetch!(:steps)

      ensure = Enum.filter(steps, &(&1.type == :ensure_databases))

      # One for the donor (the anchor, empty handle) and one naming the child.
      assert Enum.any?(ensure, &(&1.resource_handle == %{}))

      assert Enum.any?(ensure, &(get_in(&1.resource_handle, ["deployment_id"]) == child.id))
    end

    # Postgres in a media stack is infrastructure: the apps dial it on boot, and an -arr
    # app that cannot reach its database does not wait, it fails. Children used to be
    # planned in read order, so the consumer could be created first.
    test "a datastore child is created before the apps that dial it", ctx do
      {:ok, app} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      postgres_template =
        insert(:app_template,
          name: "Postgres",
          slug: "postgres-#{System.unique_integer([:positive])}",
          image: "postgres:17-alpine",
          exposure_mode: :service
        )

      {:ok, postgres} =
        Deployments.create_deployment(
          child_attrs(ctx.tenant, ctx.donor, %{
            app_template_id: postgres_template.id,
            domain: nil
          })
        )

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(ctx.donor.id))

      order =
        release
        |> Repo.preload(:steps)
        |> Map.fetch!(:steps)
        |> Enum.sort_by(& &1.position)
        |> Enum.filter(&(&1.stage == :namespace))
        |> Enum.map(&{&1.type, get_in(&1.resource_handle, ["deployment_id"])})

      # Every step for the datastore lands before the app is even created — including
      # `ensure_databases`, so the database exists by the time anything asks for it.
      last_postgres = order |> Enum.filter(&(elem(&1, 1) == postgres.id)) |> length()
      assert last_postgres == 3

      assert Enum.take(order, 3) == [
               {:netns_child_container, postgres.id},
               {:await_health, postgres.id},
               {:ensure_databases, postgres.id}
             ]

      assert {:netns_child_container, app.id} in Enum.drop(order, 3)
    end

    # Created, healthy, THEN its databases — an engine that is not up yet accepts nothing.
    test "a child's databases are ensured only after it is healthy", ctx do
      {:ok, _child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(ctx.donor.id))

      types =
        release
        |> Repo.preload(:steps)
        |> Map.fetch!(:steps)
        |> Enum.sort_by(& &1.position)
        |> Enum.filter(&(&1.stage == :namespace))
        |> Enum.map(& &1.type)

      assert types == [
               :netns_child_container,
               :await_health,
               :ensure_databases,
               :remove_previous_stack
             ]
    end

    # The donor's Traefik labels serve the CHILDREN's routes — that is the whole reason
    # a child's route change re-creates the donor. Publishing before the children were
    # (re)created advertised every one of those routes to a namespace holding nothing
    # yet, so the window between "donor healthy" and "last child healthy" served 502s on
    # names that had been working a moment earlier.
    test "a routed stack publishes ingress only after every child exists", ctx do
      {:ok, donor} = Deployments.update_deployment(ctx.donor, %{domain: "vpn.example.com"})
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, donor))

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(child.id))
      release = Repo.preload(release, :steps)

      steps = Enum.sort_by(release.steps, & &1.position)
      types = Enum.map(steps, & &1.type)

      last_child = Enum.find_index(Enum.reverse(types), &(&1 == :netns_child_container))
      last_child = length(types) - 1 - last_child

      for advertising <- [:sync_domain, :publish_dns] do
        index = Enum.find_index(types, &(&1 == advertising))

        # `Enum.find_index/2` returns nil for a step that was never planned, and in
        # Elixir's term order an atom sorts ABOVE every integer — so `nil > last_child`
        # is `true` and the ordering assertion below silently asserts nothing. The
        # third element of this list used to be `:publish_ingress`, which this donor
        # (exposure `:service`) never gets, so that iteration measured nothing at all.
        assert is_integer(index), "#{advertising} must be planned"

        assert index > last_child, "#{advertising} must come after the last child"
      end

      # And `:publish_ingress` is planned but will not act: the donor is
      # `:service`-exposed, so `ingress_published?/1` is false.
      assert :publish_ingress in types
      assert skips?(PublishIngress, donor)

      # The proxy is the exception, and is still first: it creates nothing and
      # advertises nothing — it is a precondition of the route.
      assert Enum.at(types, 0) == :ensure_ingress_proxy
    end

    # The shape this actually affects, and the one the test above sidesteps by giving
    # the donor a domain first: a gluetun donor has NO domain of its own, and every
    # name in the stack belongs to a child. `SpecBuilder` already treats that donor as
    # routed — it emits `traefik.enable=true` and multi-homes it onto the ingress
    # network precisely because the children's routes resolve to the donor's address.
    # A predicate that reads only `donor.domain` therefore plans no proxy and no
    # ingress for the one topology that needs both.
    test "a donor with no domain of its own is routed by its children", ctx do
      {:ok, _child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(ctx.donor.id))
      release = Repo.preload(release, :steps)
      types = release.steps |> Enum.sort_by(& &1.position) |> Enum.map(& &1.type)

      assert Deployments.get_deployment!(ctx.donor.id).domain in [nil, ""]
      assert :ensure_ingress_proxy in types
      refute skips?(EnsureIngressProxy, ctx.donor)

      # The attach will not act: `ingress_published?/1` requires the deployment's OWN
      # domain, and the donor's ingress membership comes from `bridge_networks`.
      assert :publish_ingress in types
      assert skips?(PublishIngress, ctx.donor)
    end

    # A donor whose children are NOT proxy-routed gains nothing from ingress, and
    # `SpecBuilder` does not multi-home it either.
    test "a donor whose children are internal-only is not routed", ctx do
      attrs = child_attrs(ctx.tenant, ctx.donor, %{exposure_mode_override: "service"})
      {:ok, _child} = Deployments.create_deployment(attrs)

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(ctx.donor.id))
      release = Repo.preload(release, :steps)
      types = release.steps |> Enum.sort_by(& &1.position) |> Enum.map(& &1.type)

      assert :ensure_ingress_proxy in types
      assert skips?(EnsureIngressProxy, ctx.donor)
      assert skips?(PublishIngress, ctx.donor)
    end

    # A stack redeploy is most often TRIGGERED by a child's route changing — that is
    # the whole reason a child's route change re-creates the donor. So the one operation
    # most likely to be moving a child's name was also the one that never synced that
    # child's Domain row or published its A record: the routing steps carried an empty
    # handle, so they all targeted the donor. Deployed standalone through
    # `deploy_release/2` the same child gets both.
    test "each routed child gets its own domain and dns steps", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(ctx.donor.id))
      release = Repo.preload(release, :steps)
      steps = Enum.sort_by(release.steps, & &1.position)

      handle = %{"deployment_id" => child.id}

      assert Enum.any?(steps, &(&1.type == :sync_domain and &1.resource_handle == handle))
      assert Enum.any?(steps, &(&1.type == :publish_dns and &1.resource_handle == handle))

      # After that child's container exists and is healthy — a name must not be
      # published ahead of the thing answering to it.
      child_health =
        Enum.find(steps, &(&1.type == :await_health and &1.resource_handle == handle))

      child_sync = Enum.find(steps, &(&1.type == :sync_domain and &1.resource_handle == handle))
      assert child_sync.position > child_health.position

      # Exactly one `publish_ingress`, the donor's, and it will not act: no domain of
      # its own, and a child has no endpoint to attach at all.
      assert Enum.count(steps, &(&1.type == :publish_ingress)) == 1
      assert skips?(PublishIngress, ctx.donor)
      assert skips?(PublishIngress, child)
    end

    # The Sonarr-behind-gluetun shape on its own: the child holds a real domain, but a
    # container in another's namespace has no endpoint to attach.
    test "a netns child with its own domain does not attach to ingress", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))
      {:ok, child} = Deployments.update_deployment(child, %{domain: "sonarr.example.com"})

      {:ok, release} = Deployments.deploy_release(Deployments.get_deployment!(child.id))
      steps = Repo.preload(release, :steps).steps
      types = Enum.map(steps, & &1.type)

      assert skips?(PublishIngress, child)

      # The name is still claimed — those steps belong to whoever holds the domain, and
      # this child does. Only the attach is skipped.
      assert :sync_domain in types
      assert :publish_dns in types
    end

    # Giving the donor a domain does NOT make the attach meaningful: a gluetun donor is
    # `exposure_mode: :service`, so `ingress_published?/1` is false via
    # `Access.proxy_mode?/1` and `publish_deployment/1` would no-op. A stray domain on a
    # non-proxy deployment is the third shape `reachability_steps/1` has to exclude.
    #
    test "a :service donor carrying a stray domain still does not attach", ctx do
      {:ok, donor} = Deployments.update_deployment(ctx.donor, %{domain: "vpn.example.com"})
      {:ok, _child} = Deployments.create_deployment(child_attrs(ctx.tenant, donor))

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(donor.id))
      steps = Repo.preload(release, :steps).steps

      assert Deployments.get_deployment!(donor.id).domain == "vpn.example.com"
      assert Enum.count(steps, &(&1.type == :publish_ingress)) == 1
      assert skips?(PublishIngress, donor)
    end

    # "Re-run deploy" on any member takes the GROUP round: re-creating one member mints
    # a container id the others are pinned to.
    test "re-running a donor drives the whole stack", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      assert {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(ctx.donor.id))
      release = Repo.preload(release, :steps)

      assert release.deployment_id == ctx.donor.id

      assert Enum.any?(
               release.steps,
               &(&1.type == :netns_child_container and
                   &1.resource_handle == %{"deployment_id" => child.id})
             )
    end

    test "re-running a child drives the stack from its donor", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      assert {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(child.id))
      release = Repo.preload(release, :steps)

      assert release.deployment_id == ctx.donor.id

      # The donor is the release's own workload, not a companion re-created behind the
      # child while its siblings stay pinned to the old id.
      types = Enum.map(release.steps, & &1.type)
      assert :app_container in types
      refute :dependency_container in types
    end

    test "re-running a member is still refused while its stack has a release in flight",
         ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, _in_flight} =
        Deployments.Releases.plan_release(ctx.donor, [
          %{
            type: :netns_child_container,
            resource_handle: %{"deployment_id" => child.id}
          }
        ])

      assert {:error, :release_active} =
               Deployments.redeploy(Deployments.get_deployment!(child.id))
    end

    test "driving the stack from the DONOR gives the same release", ctx do
      {:ok, child} = Deployments.create_deployment(child_attrs(ctx.tenant, ctx.donor))

      {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(ctx.donor.id))
      release = Repo.preload(release, :steps)

      assert release.deployment_id == ctx.donor.id

      assert Enum.any?(
               release.steps,
               &(&1.type == :netns_child_container and
                   &1.resource_handle == %{"deployment_id" => child.id})
             )
    end
  end
end
