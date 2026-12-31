defmodule Homelab.Services.ReconcilerTest do
  use Homelab.DataCase, async: false
  use Oban.Testing, repo: Homelab.ObanRepo

  import Mox
  import Homelab.Factory

  alias Homelab.Backups.Hold
  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases}
  alias Homelab.Infrastructure.TraefikAccessStub
  alias Homelab.Notifications.Notification
  alias Homelab.Repo
  alias Homelab.Services.Reconciler

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    # Insert an admin so containment alerts have a notification recipient.
    insert(:user, role: :admin)
    on_exit(fn -> Application.delete_env(:homelab, :reconciler) end)
    :ok
  end

  # Starts the reconciler with manual ticking and forces one completed pass.
  #
  # A pass runs inside the reconciler's own process, and so do the orchestrator stubs
  # `record_orchestrator_io/1` installs. Once `sync_now/0` (or any other call) has
  # replied, every message the pass sent is already in the test's mailbox, so
  # `refute_received` after it covers everything the pass did.
  defp start_and_sync! do
    pid = start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now()
    pid
  end

  # Sets the sweep mode via Settings and evicts it from the shared ETS cache after
  # the test so it can't leak into the next one (the cache is global, ETS is not
  # transactional).
  defp set_sweep_mode(mode) do
    {:ok, _} = Homelab.Settings.set("reconciler_sweep_mode", mode, category: "reconciler")
    on_exit(fn -> Homelab.Settings.evict("reconciler_sweep_mode") end)
  end

  # publish/unpublish take the WORKLOAD's id now, not a network name: they attach and
  # detach the container from the shared ingress network, which is what actually decides
  # whether Traefik can route to it. They used to connect Traefik to
  # `homelab_<tenant>_<app>_net`, a network nothing was ever on — so every "route
  # severed" alert in this file was reporting something that did not happen.
  defp record_orchestrator_io(test_pid) do
    Homelab.Mocks.Orchestrator
    |> stub(:publish, fn container_id, _network ->
      send(test_pid, {:published, container_id})
      :ok
    end)
    |> stub(:unpublish, fn container_id, _network ->
      send(test_pid, {:unpublished, container_id})
      :ok
    end)
    |> stub(:undeploy, fn id ->
      send(test_pid, {:undeployed, id})
      :ok
    end)
    |> stub(:get_service, fn id ->
      {:ok, services} = Homelab.Config.orchestrator().list_services()
      {:ok, Enum.find(services, &(&1.id == id))}
    end)
  end

  defp svc(id, attrs) do
    Map.merge(
      %{
        id: id,
        name: id,
        state: :running,
        health: :none,
        replicas: 1,
        image: "testapp:latest",
        labels: %{"homelab.managed" => "true"}
      },
      attrs
    )
  end

  defp labels(deployment),
    do: %{"homelab.managed" => "true", "homelab.deployment_id" => to_string(deployment.id)}

  describe "status convergence" do
    test "un-sticks :deploying -> :running when the container is healthy" do
      record_orchestrator_io(self())
      tenant = insert(:tenant, slug: "acme")

      template =
        insert(:app_template,
          slug: "blog",
          exposure_mode: :public,
          health_check: %{"path" => "/health"}
        )

      dep =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :deploying,
          external_id: "c1",
          domain: "blog.acme.test"
        )

      dep_id = dep.id

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [svc("c1", %{state: :running, health: :healthy})]} end)

      Phoenix.PubSub.subscribe(Homelab.PubSub, "deployments:status")
      start_and_sync!()

      assert_receive {:deployment_status, ^dep_id, :running}, 2_000
      assert Deployments.get_deployment!(dep_id).status == :running
      assert_receive {:published, "c1"}, 2_000
    end

    test "keeps :deploying while a healthcheck'd container is still starting" do
      record_orchestrator_io(self())
      template = insert(:app_template, health_check: %{"path" => "/health"})

      dep =
        insert(:deployment, app_template: template, status: :deploying, external_id: "c1")

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [svc("c1", %{state: :running, health: :starting})]} end)

      start_and_sync!()

      assert Deployments.get_deployment!(dep.id).status == :deploying
    end

    # The workloads take a moment to list, and a release can finish in it: its row then
    # names a container the list does not have.
    test "leaves alone the app of a release that finishes while the workloads are listed" do
      record_orchestrator_io(self())
      dep = insert(:deployment, status: :running, external_id: "old", domain: "blog.acme.test")
      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
      {:ok, _} = Releases.acquire_lease(release, "runner")

      stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
        Deployments.record_external_id(dep, "new")
        Releases.transition_release(release, :running, [:planning])
        Releases.clear_lease(release.id, "runner")
        {:ok, [svc("old", %{labels: labels(dep)})]}
      end)

      start_supervised!({Reconciler, interval: :manual})
      _ = Reconciler.list_orphans()
      assert %{status: :running, error_message: nil} = Deployments.get_deployment!(dep.id)
      refute_received {:unpublished, _}
    end

    test "leaves alone the app a release takes while the workloads are listed" do
      record_orchestrator_io(self())
      dep = insert(:deployment, status: :running, external_id: "old", domain: "blog.acme.test")

      stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
        {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
        {:ok, _} = Releases.acquire_lease(release, "runner")
        Deployments.record_external_id(dep, "new")
        {:ok, [svc("old", %{labels: labels(dep)})]}
      end)

      start_supervised!({Reconciler, interval: :manual})
      _ = Reconciler.list_orphans()
      assert Deployments.get_deployment!(dep.id).status == :running
    end

    test "promotes a checkless container once it has been stable" do
      Application.put_env(:homelab, :reconciler, stable_ms: 0)
      record_orchestrator_io(self())
      template = insert(:app_template, health_check: %{})

      dep =
        insert(:deployment, app_template: template, status: :deploying, external_id: "c1")

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [svc("c1", %{state: :running, health: :none})]} end)

      start_and_sync!()
      assert Deployments.get_deployment!(dep.id).status == :running
    end

    test "marks a deployment failed and alerts when its container vanishes" do
      record_orchestrator_io(self())

      dep =
        insert(:deployment, status: :running, external_id: "gone", domain: "x.acme.test")

      dep_id = dep.id

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, []} end)

      Phoenix.PubSub.subscribe(Homelab.PubSub, "deployments:status")
      start_and_sync!()

      assert_receive {:deployment_status, ^dep_id, :failed}, 2_000
      assert Deployments.get_deployment!(dep_id).status == :failed
      assert Repo.aggregate(Notification, :count, :id) >= 1
    end
  end

  describe "stranded pending deployments" do
    # `converge_one/2` returns on `external_id: nil`, and every other sweep is about
    # workloads that exist — so a `:pending` row that no release ever covered is invisible
    # to all of them. It reads on the page as "waiting on a deploy" forever, with an empty
    # Releases tab because there is genuinely nothing to show, and no amount of waiting
    # changes it.
    defp backdate!(deployment, seconds) do
      at =
        DateTime.utc_now()
        |> DateTime.add(seconds, :second)
        |> DateTime.truncate(:second)

      deployment |> Ecto.Changeset.change(status_changed_at: at) |> Repo.update!()
    end

    defp no_services do
      stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, []} end)
    end

    test "plans a release for a pending deployment nothing is driving" do
      no_services()
      dep = insert(:deployment, status: :pending, external_id: nil)
      backdate!(dep, -600)

      refute Releases.driving_release(dep.id)

      start_and_sync!()

      release = Releases.driving_release(dep.id)
      assert release, "the stranded deployment should have been given a release"
      assert release.deployment_id == dep.id
    end

    # The guard that stops this becoming a redeploy loop. A release that failed is a
    # decision for the operator to look at and re-run deliberately; re-planning it every
    # 20s would hammer a deploy that cannot succeed.
    test "leaves a deployment whose release already failed alone" do
      no_services()
      dep = insert(:deployment, status: :pending, external_id: nil)
      backdate!(dep, -600)

      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
      {:ok, _} = Releases.transition_release(release, :failed, [:planning])

      start_and_sync!()

      assert Releases.driving_release(dep.id).id == release.id
      assert Repo.aggregate(Homelab.Deployments.Release, :count) == 1
    end

    # Every planner creates rows and THEN plans, so a healthy deploy passes through
    # exactly this shape for a moment. Adopting it there would plan a second release for
    # a deployment that is already about to get one.
    test "leaves a freshly created deployment inside the grace window alone" do
      no_services()
      dep = insert(:deployment, status: :pending, external_id: nil)

      start_and_sync!()

      refute Releases.driving_release(dep.id)
    end

    test "skips a deployment an in-flight release already holds the lease on" do
      no_services()
      dep = insert(:deployment, status: :pending, external_id: nil)
      backdate!(dep, -600)

      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
      {:ok, _} = Releases.acquire_lease(release, "someone-else", 120)

      start_and_sync!()

      assert Repo.aggregate(Homelab.Deployments.Release, :count) == 1
    end
  end

  describe "deploying timeout" do
    test "fails a deployment stuck in :deploying beyond the threshold" do
      Application.put_env(:homelab, :reconciler, deploying_timeout_ms: 0)
      record_orchestrator_io(self())
      template = insert(:app_template, health_check: %{"path" => "/health"})

      # Into :deploying the way a deploy puts it there, so the row records where it came from.
      dep = insert(:deployment, app_template: template, status: :pending, external_id: "c1")
      {:ok, _} = Deployments.transition_status(dep, :deploying, [:pending])

      # Present but not ready, so convergence leaves it :deploying for the sweep.
      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [svc("c1", %{state: :running, health: :starting})]} end)

      start_and_sync!()

      updated = Deployments.get_deployment!(dep.id)
      assert updated.status == :failed
      assert updated.error_message =~ "timed out"
    end
  end

  describe "release lease awareness and heartbeat" do
    test "stamps last_reconciled_at on each reconciled deployment" do
      record_orchestrator_io(self())
      dep = insert(:deployment, status: :running, external_id: "c1")
      assert is_nil(dep.last_reconciled_at)

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [svc("c1", %{state: :running, health: :healthy})]} end)

      start_and_sync!()

      assert Deployments.get_deployment!(dep.id).last_reconciled_at
    end

    test "does not time out a deployment owned by a live-lease release" do
      Application.put_env(:homelab, :reconciler, deploying_timeout_ms: 0)
      record_orchestrator_io(self())
      template = insert(:app_template, health_check: %{"path" => "/health"})

      # Into :deploying the way a deploy puts it there, so only the lease keeps it alive.
      dep = insert(:deployment, app_template: template, status: :pending, external_id: "c1")
      {:ok, _} = Deployments.transition_status(dep, :deploying, [:pending])

      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
      {:ok, _} = Releases.acquire_lease(release, "release-owner", 120)

      # Present but not ready: without the lease the timeout sweep would fail it.
      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [svc("c1", %{state: :running, health: :starting})]} end)

      start_and_sync!()

      assert Deployments.get_deployment!(dep.id).status == :deploying
    end

    test "leaves a deployment stopped for a backup as it is, and looks again once it is back" do
      record_orchestrator_io(self())
      dep = insert(:deployment, status: :running, external_id: "c1")

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [svc("c1", %{state: :stopped, health: :none})]} end)

      {:ok, hold} = Hold.acquire(dep, :backup)
      start_and_sync!()
      assert Deployments.get_deployment!(dep.id).status == :running

      {:ok, []} = Hold.release(hold)
      _ = :sys.get_state(Reconciler)
      refute Deployments.get_deployment!(dep.id).status == :running
    end

    test "re-enqueues a release whose lease has expired" do
      record_orchestrator_io(self())
      dep = insert(:deployment, status: :pending)
      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, []} end)

      start_and_sync!()

      assert_enqueued(worker: ReleaseRunner, args: %{"release_id" => release.id})
    end

    # `resume_stuck_releases/0` is the FIRST thing `reconcile/1` does, and `reconcile/1`
    # runs inside a `handle_info`. Oban lives on its own Postgres, so a backend failure
    # raises out of `Oban.insert/1` — and a raise here does not merely skip the resume, it
    # takes the GenServer down and cancels the rest of the pass: convergence, the timeout
    # and netns sweeps, and the ingress invariant, none of which involve the job queue.
    #
    # Broken at the backend rather than by stubbing the enqueue, for the reason
    # `enqueue_or_log/1`'s own test gives: the failure mode is that `Oban.insert/1` RAISES
    # rather than returning `{:error, _}`, so a double that returns an error tuple would
    # pass over code that only handles the shape that cannot happen. The DDL runs inside
    # the sandbox transaction and is rolled back with the rest of the test.
    test "an unreachable job queue does not abort the rest of the pass" do
      record_orchestrator_io(self())
      tenant = insert(:tenant, slug: "acme")

      # Something for the resume to trip over: an unleased, non-terminal release.
      stuck = insert(:deployment, tenant: tenant, status: :pending)
      {:ok, _release} = Releases.plan_release(stuck, [%{type: :app_container}])

      # And something LATER in the same pass to prove it still ran.
      routed =
        insert(:deployment,
          tenant: tenant,
          app_template:
            insert(:app_template,
              slug: "live",
              exposure_mode: :public,
              health_check: %{"path" => "/health"}
            ),
          status: :running,
          external_id: "c1",
          domain: "live.acme.test"
        )

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [svc("c1", %{state: :running, health: :healthy})]} end)

      Homelab.ObanRepo.query!("ALTER TABLE oban_jobs RENAME TO oban_jobs_unreachable")

      pid = start_supervised!({Reconciler, interval: :manual})

      # NOT `start_and_sync!/0`, and not `sync_now/0`'s own 5s default: `Oban.Repo`
      # retries a `Postgrex.Error` five times on a 500ms-scaling backoff before it
      # reraises, so an unreachable queue costs the pass several seconds PER resumable
      # release. That cost is the subject of its own discussion; what is being asserted
      # here is only that the pass completes at all.
      :ok = Reconciler.sync_now(60_000)

      assert Process.alive?(pid)
      assert_receive {:published, "c1"}, 5_000
      assert Deployments.get_deployment!(routed.id).status == :running
    end
  end

  describe "ingress invariant" do
    # An app of its own for each: `mode` is its access mode, `workload` what Docker says of
    # its container.
    defp routed!(id, mode, status, workload) do
      insert(:deployment,
        tenant: insert(:tenant),
        app_template:
          insert(:app_template, exposure_mode: mode, health_check: %{"path" => "/health"}),
        status: status,
        external_id: id,
        domain: "#{id}.acme.test"
      )

      svc(id, workload)
    end

    defp list!(services),
      do: stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, services} end)

    # Traefik leaves out one that is not up by itself, and keeps the wrong address for one
    # that is attached again after it started.
    test "an app keeps its place on the network while it is stopped, starting or unhealthy" do
      record_orchestrator_io(self())

      list!([
        routed!("up", :public, :running, %{state: :running, health: :healthy}),
        routed!("starting", :public, :deploying, %{state: :running, health: :starting}),
        routed!("unhealthy", :public, :running, %{state: :running, health: :unhealthy}),
        routed!("stopped", :public, :stopped, %{state: :stopped}),
        routed!("crashed", :public, :failed, %{state: :stopped})
      ])

      start_and_sync!()

      for id <- ~w(up starting unhealthy stopped crashed), do: assert_received({:published, ^id})
      refute_received {:unpublished, _}
    end

    # The daemon answers a connect of a container that is waiting to be started again by
    # leaving an endpoint behind that outlives the container.
    test "an app already attached, or waiting to be started again, is not attached again" do
      record_orchestrator_io(self())

      # On its own route network, and on the shared one its label names if it was created
      # before there were route networks.
      own = fn network ->
        %{
          labels: %{"homelab.managed" => "true", "traefik.docker.network" => network},
          networks: [network, "homelab_tenant_acme"]
        }
      end

      shared = Homelab.Infrastructure.internal_network()

      list!([
        routed!("up", :public, :running, Map.put(own.("homelab_route_7"), :health, :healthy)),
        routed!("stopped", :public, :stopped, Map.put(own.(shared), :state, :stopped)),
        routed!("looping", :public, :failed, %{state: :restarting, networks: []}),
        routed!("detached", :public, :running, %{health: :healthy, networks: ["other"]})
      ])

      start_and_sync!()

      assert_received {:published, "detached"}
      for id <- ~w(up stopped looping), do: refute_received({:published, ^id})
      refute_received {:unpublished, _}
    end

    test "an app that should have no route is off the network, whether it runs or not" do
      record_orchestrator_io(self())

      list!([
        routed!("internal", :service, :running, %{state: :running, health: :healthy}),
        routed!("internal-stopped", :service, :stopped, %{state: :stopped})
      ])

      start_and_sync!()

      assert_received {:unpublished, "internal"}
      assert_received {:unpublished, "internal-stopped"}
      refute_received {:published, _}
    end

    # HIAB was killed in the middle of a move: the previous container is stopped and set
    # aside, and the release holds no lease until it is resumed.
    test "a container set aside by an interrupted release is left as the release put it" do
      record_orchestrator_io(self())

      app =
        insert(:deployment,
          app_template: insert(:app_template, exposure_mode: :public),
          status: :stopped,
          external_id: "c1",
          domain: "live.acme.test"
        )

      {:ok, release} =
        Releases.plan_release(app, [
          %{type: :set_aside_stack, resource_handle: %{"rows" => [], "set_aside" => []}},
          %{type: :app_container},
          %{type: :remove_previous_stack}
        ])

      stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
        {:ok, [svc("c1", %{state: :stopped})]}
      end)

      start_and_sync!()
      refute_received {:unpublished, "c1"}
      refute_received {:published, "c1"}

      # Settled, it is an ordinary stopped app again, which keeps its network.
      {:ok, _} = Releases.transition_release(release, :rolled_back, [:planning])
      :ok = Reconciler.sync_now()
      assert_received {:published, "c1"}
    end

    test "a running app still on the shared network is moved onto its own" do
      record_orchestrator_io(self())
      TraefikAccessStub.stage(%{ready: fn -> :ok end})
      labels = %{"homelab.managed" => "true", "traefik.docker.network" => "homelab-iab-internal"}

      app =
        insert(:deployment,
          app_template: insert(:app_template, exposure_mode: :public),
          status: :running,
          external_id: "c1",
          domain: "live.acme.test"
        )

      stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
        {:ok, [svc("c1", %{labels: labels})]}
      end)

      start_and_sync!()

      assert %{plan: %{"kind" => "route_move"}} = Releases.get_active_release(app.id)
    end

    # The access was changed to internal and the container has not been replaced yet: it
    # still carries the label, and its route network is where Traefik reaches it.
    test "a route switched off is cut on the network the container's label names" do
      record_orchestrator_io(self())
      test_pid = self()

      app =
        insert(:deployment,
          app_template: insert(:app_template, exposure_mode: :service),
          status: :running,
          external_id: "c1",
          domain: "off.acme.test"
        )

      route_network = "homelab_route_#{app.id}"

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn ->
        labels = %{"homelab.managed" => "true", "traefik.docker.network" => route_network}
        {:ok, [svc("c1", %{labels: labels})]}
      end)
      |> stub(:unpublish, fn id, network ->
        send(test_pid, {:unpublished, id, network})
        :ok
      end)

      start_and_sync!()

      assert_received {:unpublished, "c1", ^route_network}
      refute_received {:published, "c1"}
    end

    # A gluetun donor holds no name of its own — every domain in the stack belongs to a
    # child — so a `domain`-keyed query cannot see it and nothing else re-attaches it.
    defp netns_stack do
      tenant = insert(:tenant, slug: "acme")

      donor =
        insert(:deployment,
          tenant: tenant,
          app_template: insert(:app_template, slug: "gluetun", ports: []),
          domain: nil,
          status: :running,
          external_id: "vpn1"
        )

      {tenant, donor}
    end

    defp routed_child(tenant, donor) do
      insert(:deployment,
        tenant: tenant,
        app_template: insert(:app_template, slug: "sonarr", exposure_mode: :public),
        domain: "sonarr.acme.test",
        network_parent_id: donor.id,
        status: :running,
        external_id: "sonarr1"
      )
    end

    test "attaches a domainless donor whose children carry the routes" do
      record_orchestrator_io(self())
      {tenant, donor} = netns_stack()
      routed_child(tenant, donor)

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn ->
        {:ok,
         [
           svc("vpn1", %{state: :running, health: :healthy}),
           svc("sonarr1", %{state: :running, health: :healthy})
         ]}
      end)

      start_and_sync!()

      assert_receive {:published, "vpn1"}, 2_000
      refute_received {:unpublished, "vpn1"}
    end

    test "keeps a donor attached while it is unhealthy" do
      record_orchestrator_io(self())
      {tenant, donor} = netns_stack()
      routed_child(tenant, donor)

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn ->
        {:ok,
         [
           svc("vpn1", %{state: :running, health: :unhealthy}),
           svc("sonarr1", %{state: :running, health: :healthy})
         ]}
      end)

      start_and_sync!()

      assert Deployments.get_deployment!(donor.id).status == :deploying
      assert_receive {:published, "vpn1"}, 2_000
      refute_received {:unpublished, "vpn1"}
    end

    # The Gluetun loop. A stack release re-creates the donor several steps before it
    # re-creates the children that name its container id, so every child is stale for
    # that whole span — by construction, not by drift. Acting on it superseded the
    # release that was about to fix it and planned an identical one, forever.
    #
    # Deliberately unleased: the successor of a superseded release snoozes in `:planning`
    # with no lease while the outgoing runner is stuck inside the donor's health gate,
    # which for a VPN donor is minutes. That is the window the loop actually fired in, so
    # a lease-based guard is not what this is testing.
    test "does not re-drive a stale child while a release is already driving the stack" do
      record_orchestrator_io(self())
      {tenant, donor} = netns_stack()

      child =
        insert(:deployment,
          tenant: tenant,
          app_template: insert(:app_template, slug: "sonarr", exposure_mode: :service),
          domain: nil,
          network_parent_id: donor.id,
          netns_parent_external_id: "vpn0",
          status: :pending,
          external_id: nil
        )

      {:ok, release} =
        Releases.plan_release(donor, [
          %{type: :app_container, resource_handle: %{}},
          %{type: :await_health, resource_handle: %{}},
          %{type: :netns_child_container, resource_handle: %{"deployment_id" => child.id}}
        ])

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn ->
        {:ok, [svc("vpn1", %{state: :running, health: :healthy})]}
      end)

      start_and_sync!()

      assert Releases.get_release(release.id).status == :planning
      assert Deployments.get_deployment!(child.id).status == :pending
    end

    # The other half: with nothing driving the stack, a stale pin is real drift and the
    # sweep is the only thing that clears it.
    test "re-drives a stale child that no release covers" do
      record_orchestrator_io(self())
      {tenant, donor} = netns_stack()

      child =
        insert(:deployment,
          tenant: tenant,
          app_template: insert(:app_template, slug: "sonarr", exposure_mode: :service),
          domain: nil,
          network_parent_id: donor.id,
          netns_parent_external_id: "vpn0",
          status: :running,
          external_id: "sonarr1"
        )

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn ->
        {:ok, [svc("vpn1", %{state: :running, health: :healthy})]}
      end)

      start_and_sync!()

      # Re-driven: a fresh stack release now exists, anchored on the donor and carrying a
      # step for the child. The child keeps the `:failed` the sweep wrote: its container is
      # pinned to a donor that no longer exists, and that stays true until the release
      # re-creates it.
      release = Releases.get_active_release(donor.id)
      assert release

      assert Enum.any?(
               release.steps,
               &(get_in(&1.resource_handle, ["deployment_id"]) == child.id)
             )

      assert Deployments.get_deployment!(child.id).status == :failed
    end

    test "leaves a donor with no routed children off the ingress network" do
      record_orchestrator_io(self())
      {tenant, donor} = netns_stack()

      insert(:deployment,
        tenant: tenant,
        app_template: insert(:app_template, slug: "qbit", exposure_mode: :service),
        domain: nil,
        network_parent_id: donor.id,
        status: :running,
        external_id: "qbit1"
      )

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn ->
        {:ok,
         [
           svc("vpn1", %{state: :running, health: :healthy}),
           svc("qbit1", %{state: :running, health: :healthy})
         ]}
      end)

      start_and_sync!()

      refute_received {:published, "vpn1"}
    end
  end

  describe "orphan sweep" do
    defp orphan_svc(id) do
      svc(id, %{
        labels: %{
          "homelab.managed" => "true",
          "homelab.tenant" => "acme",
          "homelab.app" => "ghost"
        }
      })
    end

    test "armed mode severs immediately and removes after the grace period" do
      set_sweep_mode("armed")
      Application.put_env(:homelab, :reconciler, orphan_grace_ms: 0)
      record_orchestrator_io(self())

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [orphan_svc("rogue1")]} end)

      # First pass: detected -> route severed + alerted.
      start_and_sync!()
      assert_receive {:unpublished, "rogue1"}, 2_000
      assert Repo.aggregate(Notification, :count, :id) >= 1

      # Second pass: grace elapsed -> removed.
      :ok = Reconciler.sync_now()
      assert_receive {:undeployed, "rogue1"}, 2_000
    end

    test "an orphan's route is cut on the network its label names" do
      record_orchestrator_io(self())
      test_pid = self()

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn ->
        orphan = orphan_svc("rogue1")
        labels = Map.put(orphan.labels, "traefik.docker.network", "homelab_route_7")
        {:ok, [%{orphan | labels: labels}, orphan_svc("rogue2")]}
      end)
      |> stub(:unpublish, fn id, network ->
        send(test_pid, {:unpublished, id, network})
        :ok
      end)

      start_and_sync!()

      assert_received {:unpublished, "rogue1", "homelab_route_7"}

      # One with no such label is one from before route networks existed.
      ingress = Homelab.Infrastructure.internal_network()
      assert_received {:unpublished, "rogue2", ^ingress}
    end

    for {labels, says, says_not} <- [
          {%{"traefik.http.routers.a.rule" => "x", "traefik.tcp.routers.a.rule" => "x"},
           "Its public route was severed.", "still answers"},
          {%{"traefik.tcp.routers.a.rule" => "x"}, "It still answers on its TCP route", "severed"}
        ] do
      test "the alert says what became of its route: #{says}" do
        record_orchestrator_io(self())
        orphan = orphan_svc("rogue1")
        labels = Map.merge(orphan.labels, unquote(Macro.escape(labels)))
        orphan = %{orphan | labels: Map.put(labels, "traefik.docker.network", "homelab_route_7")}
        stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, [orphan]} end)

        start_and_sync!()

        assert [%{body: body}] = Repo.all(Notification)
        assert body =~ unquote(says)
        refute body =~ unquote(says_not)
        assert body =~ "NOT be removed automatically"
      end
    end

    test "the alert says so when its route could not be cut" do
      record_orchestrator_io(self())

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [orphan_svc("rogue1")]} end)
      |> stub(:unpublish, fn _id, _network -> {:error, :timeout} end)

      start_and_sync!()

      assert [%{body: body}] = Repo.all(Notification)
      assert body =~ "Its public route could not be severed: :timeout."
    end

    # Settings › Infrastructure lists them, and a pass can take longer than a page waits.
    test "are listed while a pass is running" do
      record_orchestrator_io(self())
      test_pid = self()
      stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, [orphan_svc("rogue1")]} end)
      start_and_sync!()

      stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
        send(test_pid, {:listing, self()})
        receive(do: (:go_on -> {:ok, []}))
      end)

      Reconciler.request_sync()
      assert_receive {:listing, reconciler}
      assert [%{id: "rogue1"}] = Reconciler.list_orphans()

      send(reconciler, :go_on)
      _ = :sys.get_state(reconciler)
      assert Reconciler.list_orphans() == []
    end

    test "default (sever-only) severs and lists the orphan but never removes it" do
      # No mode set -> default sever_only.
      Application.put_env(:homelab, :reconciler, orphan_grace_ms: 0)
      record_orchestrator_io(self())

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [orphan_svc("rogue1")]} end)

      start_and_sync!()
      # Sweep several times: grace is 0, but sever-only must never undeploy.
      :ok = Reconciler.sync_now()
      :ok = Reconciler.sync_now()

      assert_receive {:unpublished, "rogue1"}, 2_000
      refute_received {:undeployed, "rogue1"}

      assert [%{id: "rogue1", tenant: "acme", app: "ghost"}] = Reconciler.list_orphans()
    end

    test "row deleted out-of-band: severed in sever-only, deleted in armed" do
      # A managed container labeled with a deployment_id whose row was deleted
      # out-of-band. In default mode it is severed but kept; armed reaps it.
      Application.put_env(:homelab, :reconciler, orphan_grace_ms: 0)
      record_orchestrator_io(self())

      dep = insert(:deployment, external_id: "c9")
      dep_id = dep.id
      Repo.delete!(dep)

      container =
        svc("c9", %{
          labels: %{
            "homelab.managed" => "true",
            "homelab.tenant" => "acme",
            "homelab.app" => "ghost",
            "homelab.deployment_id" => to_string(dep_id)
          }
        })

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [container]} end)

      start_and_sync!()
      :ok = Reconciler.sync_now()
      :ok = Reconciler.sync_now()
      refute_received {:undeployed, "c9"}

      # Arm it: now the orphan is genuinely reaped (grace 0 -> next pass).
      set_sweep_mode("armed")
      :ok = Reconciler.sync_now()
      assert_receive {:undeployed, "c9"}, 2_000
    end

    test "adoption cutover window: protected by an existing row even without a lease" do
      set_sweep_mode("armed")
      Application.put_env(:homelab, :reconciler, orphan_grace_ms: 0)
      record_orchestrator_io(self())

      # Row exists, external_id not yet persisted, no active lease.
      dep = insert(:deployment, external_id: nil)

      container =
        svc("adopting1", %{
          labels: %{
            "homelab.managed" => "true",
            "homelab.deployment_id" => to_string(dep.id)
          }
        })

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [container]} end)

      start_and_sync!()
      :ok = Reconciler.sync_now()

      # Protected by its existing deployment row, so it is never treated as an
      # orphan — no undeploy even in armed mode with zero grace.
      refute_received {:undeployed, "adopting1"}
    end

    test "arming resets the grace clock for already-tracked orphans" do
      Application.put_env(:homelab, :reconciler, orphan_grace_ms: 60_000)
      record_orchestrator_io(self())

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [orphan_svc("rogue1")]} end)

      # Tracked in sever-only first.
      start_and_sync!()
      assert_receive {:unpublished, "rogue1"}, 2_000

      # Arm: first armed pass must not delete (grace just reset).
      set_sweep_mode("armed")
      :ok = Reconciler.sync_now()
      refute_received {:undeployed, "rogue1"}
    end

    test "paused mode does nothing" do
      set_sweep_mode("paused")
      Application.put_env(:homelab, :reconciler, orphan_grace_ms: 0)
      record_orchestrator_io(self())

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [orphan_svc("rogue1")]} end)

      start_and_sync!()
      :ok = Reconciler.sync_now()

      refute_received {:unpublished, _}
      refute_received {:undeployed, "rogue1"}
    end

    test "remove_orphan/1 removes a tracked orphan and rejects unknown ids" do
      Application.put_env(:homelab, :reconciler, orphan_grace_ms: 0)
      record_orchestrator_io(self())

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [orphan_svc("rogue1")]} end)

      start_and_sync!()
      assert [%{id: "rogue1"}] = Reconciler.list_orphans()

      assert {:error, :not_orphaned} = Reconciler.remove_orphan("nope")
      refute_received {:undeployed, "nope"}

      assert :ok = Reconciler.remove_orphan("rogue1")
      assert_receive {:undeployed, "rogue1"}, 2_000
      assert Reconciler.list_orphans() == []
    end

    test "never reaps a container labeled homelab.adopted, even past the grace period" do
      set_sweep_mode("armed")
      Application.put_env(:homelab, :reconciler, orphan_grace_ms: 0)
      record_orchestrator_io(self())

      adopted =
        svc("adopted1", %{
          labels: %{"homelab.managed" => "true", "homelab.adopted" => "true"}
        })

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [adopted]} end)

      start_and_sync!()
      :ok = Reconciler.sync_now()

      refute_received {:unpublished, _}
      refute_received {:undeployed, "adopted1"}
    end

    test "never reaps a container whose deployment holds an active release lease" do
      set_sweep_mode("armed")
      Application.put_env(:homelab, :reconciler, orphan_grace_ms: 0)
      record_orchestrator_io(self())

      dep = insert(:deployment, external_id: nil)

      {:ok, release} =
        Homelab.Deployments.Releases.plan_release(dep, [%{type: :app_container}])

      {:ok, _} = Homelab.Deployments.Releases.acquire_lease(release, "owner", 600)

      leased =
        svc("leased1", %{
          labels: %{"homelab.managed" => "true", "homelab.deployment_id" => to_string(dep.id)}
        })

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [leased]} end)

      start_and_sync!()
      :ok = Reconciler.sync_now()

      refute_received {:undeployed, "leased1"}
    end
  end

  describe "external bypass audit" do
    test "alerts once when a running deployment publishes host ports" do
      record_orchestrator_io(self())

      template =
        insert(:app_template,
          health_check: %{"path" => "/health"},
          ports: [%{"container" => 8080, "published" => true, "host_port" => 8080}]
        )

      insert(:deployment,
        app_template: template,
        status: :running,
        external_id: "c1",
        domain: "ports.acme.test"
      )

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [svc("c1", %{state: :running, health: :healthy})]} end)

      start_and_sync!()
      :ok = Reconciler.sync_now()

      bypass_alerts =
        Notification
        |> Repo.all()
        |> Enum.filter(&(&1.title == "External port bypass"))

      assert length(bypass_alerts) == 1
    end
  end

  describe "request_sync/0" do
    test "is a safe no-op when the reconciler is not running" do
      assert :ok = Reconciler.request_sync()
    end
  end
end
