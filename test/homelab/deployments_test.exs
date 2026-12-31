defmodule Homelab.DeploymentsTest do
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Release, ReleaseRunner, Releases}

  setup :set_mox_global
  setup :verify_on_exit!

  # Default so the DNS push path (read-back before create) works in deploy tests.
  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    :ok
  end

  # Every domain-bearing deploy asks `do_deploy/1` to ensure the ingress proxy first.
  # With no daemon and no TRAEFIK_DNS_API_TOKEN that is a real failure these tests are
  # not about, so state the answer instead — the same seam the saga's ingress step and
  # `GatewayProvisioner` read. Tests that ARE about the answer override it.
  setup do
    prev = Application.get_env(:homelab, :ingress_proxy_ensurer)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:homelab, :ingress_proxy_ensurer)
        fun -> Application.put_env(:homelab, :ingress_proxy_ensurer, fun)
      end
    end)

    :ok
  end

  describe "redeploy/1" do
    setup do
      tenant = insert(:tenant)
      app = insert(:deployment, tenant: tenant, status: :failed, external_id: "old-app")
      companion = insert(:deployment, tenant: tenant, status: :pending, external_id: nil)

      {:ok, release} =
        Homelab.Deployments.Releases.plan_release(app, [
          %{type: :dependency_container, resource_handle: %{"deployment_id" => companion.id}},
          %{type: :await_health, resource_handle: %{"deployment_id" => companion.id}},
          %{type: :app_container},
          %{type: :await_health}
        ])

      %{app: app, companion: companion, release: release}
    end

    defp retire(release),
      do: release |> Ecto.Changeset.change(status: :rolled_back) |> Homelab.Repo.update!()

    # The rows keep naming the containers they had: nothing has been replaced until the
    # release's container steps run, and a release that fails first leaves them as they were.
    test "plans a fresh release and leaves every row naming its container", %{
      app: app,
      companion: companion,
      release: release
    } do
      retire(release)

      assert {:ok, new_release} = Deployments.redeploy(app)
      assert new_release.id != release.id

      assert Deployments.get_deployment!(app.id).status == :failed
      assert Deployments.get_deployment!(app.id).external_id == "old-app"
      assert Deployments.get_deployment!(companion.id).status == :pending

      companion_id = companion.id

      assert companion_id in (new_release.steps
                              |> Enum.filter(&(&1.type == :dependency_container))
                              |> Enum.map(& &1.resource_handle["deployment_id"]))
    end

    test "re-drives from a companion, anchoring the new release on the app", %{
      app: app,
      companion: companion,
      release: release
    } do
      retire(release)

      assert {:ok, new_release} = Deployments.redeploy(companion)
      assert new_release.deployment_id == app.id
    end

    test "refuses while a release is still in flight", %{app: app} do
      # The setup release is :planning (active) — re-running would race the saga.
      assert {:error, :release_active} = Deployments.redeploy(app)
    end

    test "deploys standalone when there is no prior release" do
      solo = insert(:deployment, status: :failed, external_id: "x")

      assert {:ok, release} = Deployments.redeploy(solo)
      assert release.deployment_id == solo.id

      reloaded = Deployments.get_deployment!(solo.id)
      assert reloaded.status == :failed
      assert reloaded.external_id == "x"
    end
  end

  describe "reconverge_release/1" do
    test "plans a config-change release for the deployment and nothing else" do
      deployment = insert(:deployment, status: :running, external_id: "live-1")

      assert {:ok, release} = Deployments.reconverge_release(deployment)

      assert release.deployment_id == deployment.id
      assert release.plan["kind"] == "reconfigure"

      types = Enum.map(Enum.sort_by(release.steps, & &1.position), & &1.type)
      assert :app_container in types
      assert :await_health in types
    end

    test "plans the lifecycle stages in order, with no companion block" do
      deployment = insert(:deployment, status: :running, external_id: "live-2")

      assert {:ok, release} = Deployments.reconverge_release(deployment)

      assert release.steps
             |> Enum.sort_by(& &1.position)
             |> Enum.map(&{&1.stage, &1.type}) == [
               {:prepare, :ensure_ingress_proxy},
               {:prepare, :provision_credentials},
               {:prepare, :pull_image},
               {:prepare, :ensure_route_network},
               {:workload, :app_container},
               {:workload, :await_health},
               {:workload, :ensure_databases},
               {:naming, :sync_domain},
               {:naming, :publish_dns},
               {:reachability, :publish_ingress},
               {:verification, :verify_public_url}
             ]

      assert %{resource_handle: %{"deployment_id" => id}} =
               Enum.find(release.steps, &(&1.type == :pull_image))

      assert id == deployment.id
    end

    # The whole reason this is not `redeploy/1`. A version bump on an app must not take
    # the datastore behind it down: that companion is not in the step list, and its row
    # keeps the container id it is running under.
    test "leaves a companion of the previous release alone" do
      tenant = insert(:tenant)
      app = insert(:deployment, tenant: tenant, status: :running, external_id: "app-1")
      companion = insert(:deployment, tenant: tenant, status: :running, external_id: "db-1")

      {:ok, previous} =
        Homelab.Deployments.Releases.plan_release(app, [
          %{type: :dependency_container, resource_handle: %{"deployment_id" => companion.id}},
          %{type: :app_container},
          %{type: :await_health}
        ])

      previous |> Ecto.Changeset.change(status: :running) |> Homelab.Repo.update!()

      assert {:ok, release} = Deployments.reconverge_release(app)

      refute Enum.any?(release.steps, &(&1.type == :dependency_container))

      still_up = Deployments.get_deployment!(companion.id)
      assert still_up.status == :running
      assert still_up.external_id == "db-1"
    end

    # Until `DeployContainer` replaces it, the running container is still the one serving,
    # and a release that fails before then leaves it serving.
    test "leaves the edited deployment naming the container that is running" do
      deployment = insert(:deployment, status: :running, external_id: "live-2")

      assert {:ok, _release} = Deployments.reconverge_release(deployment)

      reloaded = Deployments.get_deployment!(deployment.id)
      assert reloaded.status == :running
      assert reloaded.external_id == "live-2"
    end

    # The newest plan wins. Refusing here made the LAST save the one that lost: the row
    # held the new config and the container kept running the old, with nothing to say so.
    test "supersedes the release already in flight instead of refusing" do
      deployment = insert(:deployment, status: :running, external_id: "live-3")

      {:ok, outgoing} =
        Homelab.Deployments.Releases.plan_release(deployment, [%{type: :app_container}])

      assert {:ok, successor} = Deployments.reconverge_release(deployment)
      assert successor.id != outgoing.id

      outgoing = Homelab.Deployments.Releases.get_release(outgoing.id)
      assert outgoing.status == :superseded
      assert outgoing.error_message == Homelab.Deployments.Releases.supersede_note()

      # Handed over, not rolled back: no step was compensated, so nothing the outgoing
      # release had already built was torn down under the successor.
      assert Enum.all?(outgoing.steps, &(&1.status in [:pending, :running, :completed]))
    end

    # Superseding is scoped to releases anchored on THIS deployment. A wider release that
    # merely names it as a companion is somebody else's deploy: standing it down because
    # its datastore was edited would abandon the app half-provisioned, and the successor
    # covers only the datastore, so nothing would ever finish the app.
    test "refuses while another deployment's release drives it as a companion" do
      tenant = insert(:tenant)
      app = insert(:deployment, tenant: tenant, status: :running, external_id: "app-2")
      companion = insert(:deployment, tenant: tenant, status: :running, external_id: "db-2")

      {:ok, active} =
        Homelab.Deployments.Releases.plan_release(app, [
          %{type: :dependency_container, resource_handle: %{"deployment_id" => companion.id}},
          %{type: :app_container}
        ])

      assert {:error, {:release_in_flight, _}} = Deployments.reconverge_release(companion)

      # Refused BEFORE the reset, so the row still carries what the in-flight release
      # needs to compensate with.
      assert Deployments.get_deployment!(companion.id).external_id == "db-2"
      assert Homelab.Deployments.Releases.get_release(active.id).status == :planning
    end

    # An adoption's steps move data. Standing one down at a step boundary and pointing a
    # fresh container at the half-made copy is the one handover that can lose bytes.
    test "refuses to supersede an adoption" do
      deployment = insert(:deployment, status: :running, external_id: "live-5")

      {:ok, adoption} =
        Homelab.Deployments.Releases.plan_release(
          deployment,
          [%{type: :adopt_volume}, %{type: :adopt_container}],
          plan: %{"kind" => "adoption"}
        )

      assert {:error, {:release_in_flight, _}} = Deployments.reconverge_release(deployment)
      assert Homelab.Deployments.Releases.get_release(adoption.id).status == :planning
      assert Deployments.get_deployment!(deployment.id).external_id == "live-5"
    end

    # A rollback is undoing itself; stopping it midway strands whatever it had not yet
    # compensated. `supersede_release/1` only transitions from :planning/:provisioning,
    # so this falls out of the CAS rather than needing a case of its own.
    test "refuses to supersede a release that is rolling back" do
      deployment = insert(:deployment, status: :running, external_id: "live-6")

      {:ok, release} =
        Homelab.Deployments.Releases.plan_release(deployment, [%{type: :app_container}])

      {:ok, _} =
        Homelab.Deployments.Releases.transition_release(release, :rolling_back, [:planning])

      assert {:error, {:release_in_flight, _}} = Deployments.reconverge_release(deployment)
      assert Homelab.Deployments.Releases.get_release(release.id).status == :rolling_back
    end

    # A config save is the operation most likely to have MOVED the route, and the labels
    # that serve it live on the container this release replaces — so the name and
    # reachability steps have to be replanned, not assumed still correct.
    test "replans the ingress steps for a deployment that holds a domain" do
      deployment =
        insert(:deployment,
          status: :running,
          external_id: "live-4",
          domain: "app.example.com",
          exposure_mode_override: "public"
        )

      assert {:ok, release} = Deployments.reconverge_release(deployment)

      types = Enum.map(release.steps, & &1.type)
      assert :sync_domain in types
      assert :publish_dns in types
    end
  end

  describe "redeploy/1 on a network-namespace stack" do
    setup do
      tenant = insert(:tenant)
      donor = insert(:deployment, tenant: tenant, status: :running, external_id: "gluetun-1")

      # Distinct ports: everything in one namespace shares a port space, and the
      # changeset refuses a collision — the same reason a real *arr stack gives each
      # app its own port.
      children =
        for {slug, port} <- [{"sonarr", 8989}, {"radarr", 7878}, {"lidarr", 8686}] do
          insert(:deployment,
            tenant: tenant,
            app_template:
              insert(:app_template,
                slug: slug,
                ports: [%{"container" => port, "protocol" => "tcp"}]
              ),
            status: :pending,
            external_id: nil,
            network_parent_id: donor.id
          )
        end

      %{donor: donor, children: children}
    end

    defp child_targets(release) do
      release.steps
      |> Enum.filter(&(&1.type == :netns_child_container))
      |> Enum.map(&get_in(&1.resource_handle, ["deployment_id"]))
      |> Enum.sort()
    end

    # The bug this covers: pressing "Re-run deploy" on a tunneled app resolved the
    # DONOR-anchored stack release, took its `deployment_id` as the app, and found no
    # companions — a stack release records children as `:netns_child_container`, and the
    # extraction only looked at `:dependency_container`. So it planned a release that
    # re-created gluetun on its own: the donor came back with a NEW container id, every
    # child still named the old one, and the release reported success having deployed
    # nothing the operator pressed the button about.
    test "re-driving a child re-drives the whole stack", %{donor: donor, children: children} do
      [sonarr | _] = children

      assert {:ok, release} = Deployments.redeploy(sonarr)

      # Anchored on the donor: its container id is what the children are pinned to, so it
      # has to be created first and the children after it.
      assert release.deployment_id == donor.id

      assert child_targets(release) == Enum.sort(Enum.map(children, & &1.id))
    end

    test "re-driving the donor re-drives the same stack", %{donor: donor, children: children} do
      assert {:ok, release} = Deployments.redeploy(donor)

      assert release.deployment_id == donor.id
      assert child_targets(release) == Enum.sort(Enum.map(children, & &1.id))
    end

    # The precise regression guard. A release that creates the donor and stops is the
    # shape that leaves the stack unstartable, so assert it is never planned.
    test "never plans a donor-only release from inside a stack", %{children: children} do
      [sonarr | _] = children

      assert {:ok, release} = Deployments.redeploy(sonarr)

      refute release.steps
             |> Enum.map(& &1.type)
             |> Enum.filter(&(&1 in [:app_container, :netns_child_container]))
             |> Kernel.==([:app_container])
    end

    test "a deployment outside any namespace still takes the standalone path" do
      solo = insert(:deployment, status: :failed, external_id: "solo-1")

      assert {:ok, release} = Deployments.redeploy(solo)

      assert release.deployment_id == solo.id
      refute :netns_child_container in Enum.map(release.steps, & &1.type)
    end
  end

  describe "list_stranded_pending/1" do
    test "finds a pending deployment with no container, older than the bound" do
      old = insert(:deployment, status: :pending, external_id: nil)
      backdate(old, -600)

      assert [found] = Deployments.list_stranded_pending(minutes_ago(2))
      assert found.id == old.id
    end

    test "ignores a row that is still within the grace window" do
      insert(:deployment, status: :pending, external_id: nil)

      assert Deployments.list_stranded_pending(minutes_ago(2)) == []
    end

    test "ignores rows that already have a container, or are not pending" do
      backdate(insert(:deployment, status: :pending, external_id: "c1"), -600)
      backdate(insert(:deployment, status: :running, external_id: nil), -600)

      assert Deployments.list_stranded_pending(minutes_ago(2)) == []
    end
  end

  defp minutes_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 60, :second)

  # `status_changed_at` is the bound, and an insert stamps it as now.
  defp backdate(deployment, seconds) do
    at = DateTime.add(DateTime.utc_now(), seconds, :second)

    deployment
    |> Ecto.Changeset.change(status_changed_at: DateTime.truncate(at, :second))
    |> Homelab.Repo.update!()
  end

  describe "list_deployments/0" do
    test "returns all deployments with preloaded associations" do
      insert(:deployment)
      insert(:deployment)

      deployments = Deployments.list_deployments()
      assert length(deployments) == 2
      assert hd(deployments).tenant != nil
      assert hd(deployments).app_template != nil
    end

    test "returns empty list when no deployments exist" do
      assert Deployments.list_deployments() == []
    end
  end

  describe "list_deployments_for_tenant/1" do
    test "returns only deployments for the given tenant" do
      tenant = insert(:tenant)
      other_tenant = insert(:tenant)
      insert(:deployment, tenant: tenant)
      insert(:deployment, tenant: tenant)
      insert(:deployment, tenant: other_tenant)

      deployments = Deployments.list_deployments_for_tenant(tenant.id)
      assert length(deployments) == 2
      assert Enum.all?(deployments, &(&1.tenant_id == tenant.id))
    end

    test "returns empty list when tenant has no deployments" do
      tenant = insert(:tenant)
      assert Deployments.list_deployments_for_tenant(tenant.id) == []
    end

    test "preloads app_template" do
      tenant = insert(:tenant)
      insert(:deployment, tenant: tenant)

      [deployment] = Deployments.list_deployments_for_tenant(tenant.id)
      assert deployment.app_template != nil
      assert deployment.app_template.name != nil
    end
  end

  describe "list_desired_states/0" do
    test "returns deployments with active statuses" do
      insert(:deployment, status: :pending)
      insert(:deployment, status: :deploying)
      insert(:deployment, status: :running)
      insert(:deployment, status: :failed)
      insert(:deployment, status: :stopped)
      insert(:deployment, status: :removing)

      desired = Deployments.list_desired_states()
      statuses = Enum.map(desired, & &1.status)

      assert length(desired) == 4
      assert :pending in statuses
      assert :deploying in statuses
      assert :running in statuses
      assert :failed in statuses
      refute :stopped in statuses
      refute :removing in statuses
    end
  end

  describe "get_deployment/1" do
    test "returns deployment with preloaded associations" do
      deployment = insert(:deployment)
      assert {:ok, found} = Deployments.get_deployment(deployment.id)
      assert found.id == deployment.id
      assert found.tenant != nil
      assert found.app_template != nil
    end

    test "returns error when not found" do
      assert {:error, :not_found} = Deployments.get_deployment(0)
    end
  end

  describe "get_deployment!/1" do
    test "returns deployment with preloaded associations" do
      deployment = insert(:deployment)
      found = Deployments.get_deployment!(deployment.id)
      assert found.id == deployment.id
      assert found.tenant != nil
      assert found.app_template != nil
    end

    test "raises when not found" do
      assert_raise Ecto.NoResultsError, fn ->
        Deployments.get_deployment!(0)
      end
    end
  end

  describe "get_deployment_for_tenant/2" do
    test "returns deployment scoped to tenant" do
      tenant = insert(:tenant)
      deployment = insert(:deployment, tenant: tenant)

      assert {:ok, found} = Deployments.get_deployment_for_tenant(tenant.id, deployment.id)
      assert found.id == deployment.id
    end

    test "returns error when deployment belongs to different tenant" do
      tenant = insert(:tenant)
      other_tenant = insert(:tenant)
      deployment = insert(:deployment, tenant: other_tenant)

      assert {:error, :not_found} =
               Deployments.get_deployment_for_tenant(tenant.id, deployment.id)
    end
  end

  describe "create_deployment/1" do
    test "creates a deployment with valid attrs" do
      tenant = insert(:tenant)
      template = insert(:app_template)

      attrs = %{
        tenant_id: tenant.id,
        app_template_id: template.id,
        domain: "app.friends.homelab.local"
      }

      assert {:ok, %Deployment{} = deployment} = Deployments.create_deployment(attrs)
      assert deployment.status == :pending
      assert deployment.tenant_id == tenant.id
      assert deployment.app_template_id == template.id
      assert deployment.domain == "app.friends.homelab.local"
    end

    test "preloads tenant and app_template on created deployment" do
      tenant = insert(:tenant)
      template = insert(:app_template)

      attrs = %{tenant_id: tenant.id, app_template_id: template.id}
      assert {:ok, deployment} = Deployments.create_deployment(attrs)
      assert deployment.tenant.id == tenant.id
      assert deployment.app_template.id == template.id
    end

    test "returns error with missing required fields" do
      assert {:error, changeset} = Deployments.create_deployment(%{})
      assert errors_on(changeset).tenant_id != []
      assert errors_on(changeset).app_template_id != []
    end

    test "creates a deployment with variables" do
      tenant = insert(:tenant)
      template = insert(:app_template)

      attrs = %{
        tenant_id: tenant.id,
        app_template_id: template.id,
        env: %{"CUSTOM_VAR" => "value"}
      }

      assert {:ok, deployment} = Deployments.create_deployment(attrs)
      assert env_of(deployment) == %{"CUSTOM_VAR" => "value"}
    end
  end

  describe "update_deployment/2" do
    test "updates deployment attributes" do
      deployment = insert(:deployment, status: :pending)

      assert {:ok, updated} =
               Deployments.update_deployment(deployment, %{
                 status: :running,
                 domain: "new.homelab.local"
               })

      assert updated.status == :running
      assert updated.domain == "new.homelab.local"
    end

    test "returns error with invalid data" do
      deployment = insert(:deployment)
      assert {:error, changeset} = Deployments.update_deployment(deployment, %{status: :bogus})
      assert errors_on(changeset).status != []
    end

    test "preloads associations after update" do
      deployment = insert(:deployment)
      assert {:ok, updated} = Deployments.update_deployment(deployment, %{status: :running})
      assert updated.tenant != nil
      assert updated.app_template != nil
    end
  end

  describe "update_status/2,3" do
    test "updates deployment status" do
      deployment = insert(:deployment, status: :pending)
      assert {:ok, updated} = Deployments.update_status(deployment, :deploying)
      assert updated.status == :deploying
    end

    test "updates status with external_id" do
      deployment = insert(:deployment, status: :pending)

      assert {:ok, updated} =
               Deployments.update_status(deployment, :deploying, external_id: "svc_123")

      assert updated.status == :deploying
      assert updated.external_id == "svc_123"
    end

    test "updates status with error message" do
      deployment = insert(:deployment, status: :deploying)

      assert {:ok, updated} =
               Deployments.update_status(deployment, :failed, error: "Container crashed")

      assert updated.status == :failed
      assert updated.error_message == "Container crashed"
    end
  end

  describe "mark_for_removal/1" do
    test "sets status to removing" do
      deployment = insert(:deployment, status: :running)
      assert {:ok, updated} = Deployments.mark_for_removal(deployment)
      assert updated.status == :removing
    end
  end

  describe "mark_reconciled/1" do
    test "sets last_reconciled_at to now" do
      deployment = insert(:deployment)
      assert {:ok, updated} = Deployments.mark_reconciled(deployment)
      assert updated.last_reconciled_at != nil
    end
  end

  describe "delete_deployment/1" do
    test "deletes a deployment" do
      deployment = insert(:deployment)
      assert {:ok, _} = Deployments.delete_deployment(deployment)
      assert {:error, :not_found} = Deployments.get_deployment(deployment.id)
    end

    test "deletes its DNS records first, and is refused when the provider refuses" do
      {deployment, record} = deployment_with_record()

      expect(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, "rec_app" ->
        {:error, {:api_error, 403, "read only"}}
      end)

      assert Deployments.delete_deployment(deployment) ==
               {:error,
                {:dns_deletion_failed, [{"app.example.com", "Mock DNS answered 403: read only"}]}}

      assert {:ok, _} = Deployments.get_deployment(deployment.id)

      expect(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, "rec_app" -> :ok end)
      assert {:ok, _} = Deployments.delete_deployment(deployment)
      assert {:error, :not_found} = Homelab.Networking.get_dns_record(record.id)
    end
  end

  # A running app with one record at the internal provider.
  defp deployment_with_record do
    deployment =
      insert(:deployment, status: :running, external_id: "ext_123", domain: "app.example.com")

    record =
      insert(:dns_record,
        dns_zone: insert(:dns_zone, name: "example.com"),
        deployment: deployment,
        name: "app",
        scope: :internal,
        provider_record_id: "rec_app"
      )

    {deployment, record}
  end

  describe "stop_deployment/1" do
    test "calls orchestrator.undeploy and sets status to stopped" do
      deployment = insert(:deployment, status: :running, external_id: "ext_123")

      Homelab.Mocks.Orchestrator
      |> expect(:undeploy, fn "ext_123" -> :ok end)

      assert {:ok, stopped} = Deployments.stop_deployment(deployment)
      assert stopped.status == :stopped
      assert stopped.external_id == nil
      assert stopped.stop_reason == :operator
    end

    test "returns the orchestrator's error and leaves the row when the container stays" do
      deployment = insert(:deployment, status: :running, external_id: "ext_123")

      Homelab.Mocks.Orchestrator
      |> expect(:undeploy, fn "ext_123" -> {:error, :daemon_unreachable} end)

      assert Deployments.stop_deployment(deployment) == {:error, :daemon_unreachable}

      row = Deployments.get_deployment!(deployment.id)
      assert {row.status, row.external_id, row.stop_reason} == {:running, "ext_123", nil}
    end

    test "handles deployment with no external_id" do
      deployment = insert(:deployment, status: :pending, external_id: nil)

      assert {:ok, stopped} = Deployments.stop_deployment(deployment)
      assert stopped.status == :stopped
      assert stopped.external_id == nil
    end
  end

  # Start plans a release; the container is deployed when the release runs. These run it
  # the way the release queue would.
  describe "start_deployment/1" do
    setup :release_orchestrator

    test "plans a start release that deploys the container when it runs" do
      deployment = insert(:deployment, status: :stopped, stop_reason: :operator)

      assert {:ok, %Release{} = release} = Deployments.start_deployment(deployment)
      assert release.plan["kind"] == "start"
      assert Deployments.get_deployment!(deployment.id).status == :stopped

      # Mox is strict: deploy is expected only now, so a deploy during planning fails.
      expect(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:ok, "container_123"} end)

      assert ReleaseRunner.run(release.id, owner: "t") == :ok
      assert Releases.get_release(release.id).status == :running

      # The reconciler moves it on from :deploying once it sees the container up.
      started = Deployments.get_deployment!(deployment.id)
      assert started.status == :deploying
      assert started.external_id == "container_123"
      assert started.stop_reason == nil
    end

    test "a deploy the orchestrator refuses rolls the release back and marks the row failed" do
      deployment = insert(:deployment, status: :stopped, stop_reason: :operator)
      {:ok, release} = Deployments.start_deployment(deployment)

      expect(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:error, "out of resources"} end)

      assert {:cancel, _} = ReleaseRunner.run(release.id, owner: "t")

      release = Releases.get_release(release.id)
      assert release.status == :rolled_back
      assert release.error_message =~ "out of resources"

      # The operator asked for it to run and it could not: it reads as failed, no longer
      # as stopped by them.
      row = Deployments.get_deployment!(deployment.id)
      assert {row.status, row.external_id, row.stop_reason} == {:failed, nil, nil}
      assert row.error_message =~ "out of resources"
    end
  end

  defp release_orchestrator(_ctx) do
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    on_exit(fn -> Application.delete_env(:homelab, :await_health_interval_ms) end)

    Homelab.Mocks.Orchestrator
    |> stub(:pull, fn spec -> {:ok, "sha256:" <> spec.image} end)
    |> stub(:get_service, fn id ->
      {:ok, %{id: id, state: :running, health: :healthy, labels: %{}}}
    end)
    |> stub(:publish, fn _id, _network -> :ok end)

    stub(Homelab.Mocks.DnsProvider, :create_record, fn _zone, _record -> {:ok, %{id: "r1"}} end)
    :ok
  end

  describe "restart_deployment/1" do
    test "calls orchestrator.restart and sets status to deploying" do
      deployment = insert(:deployment, status: :running, external_id: "ext_123")

      Homelab.Mocks.Orchestrator
      |> expect(:restart, fn "ext_123" -> :ok end)

      assert {:ok, restarted} = Deployments.restart_deployment(deployment)
      assert restarted.status == :deploying
    end

    test "returns error when deployment has no external_id" do
      deployment = insert(:deployment, status: :pending, external_id: nil)

      assert {:error, :not_deployed} = Deployments.restart_deployment(deployment)
    end

    test "returns error when orchestrator restart fails" do
      deployment = insert(:deployment, status: :running, external_id: "ext_123")

      Homelab.Mocks.Orchestrator
      |> expect(:restart, fn "ext_123" -> {:error, "service not found"} end)

      assert {:error, "service not found"} = Deployments.restart_deployment(deployment)
    end
  end

  describe "destroy_deployment/1" do
    test "calls orchestrator.undeploy and deletes the deployment" do
      deployment = insert(:deployment, status: :running, external_id: "ext_123")

      Homelab.Mocks.Orchestrator
      |> expect(:undeploy, fn "ext_123" -> :ok end)

      assert {:ok, _} = Deployments.destroy_deployment(deployment)
      assert {:error, :not_found} = Deployments.get_deployment(deployment.id)
    end

    test "deletes deployment even without external_id" do
      deployment = insert(:deployment, status: :pending, external_id: nil)

      assert {:ok, _} = Deployments.destroy_deployment(deployment)
      assert {:error, :not_found} = Deployments.get_deployment(deployment.id)
    end

    test "deletes the DNS records while the app is still running" do
      {deployment, record} = deployment_with_record()
      test = self()

      expect(Homelab.Mocks.DnsProvider, :delete_record, fn zone, "rec_app" ->
        send(test, {:record_deleted, zone.name})
        :ok
      end)

      expect(Homelab.Mocks.Orchestrator, :undeploy, fn "ext_123" ->
        assert_received {:record_deleted, "example.com"}
        :ok
      end)

      assert {:ok, _} = Deployments.destroy_deployment(deployment)
      assert {:error, :not_found} = Homelab.Networking.get_dns_record(record.id)
    end

    test "stops nothing and keeps everything when the DNS provider refuses" do
      # No undeploy expectation => the container may not be touched.
      {deployment, record} = deployment_with_record()

      expect(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, "rec_app" ->
        {:error, {:connection_error, %Req.TransportError{reason: :timeout}}}
      end)

      assert {:error, {:dns_deletion_failed, [{"app.example.com", reason}]}} =
               Deployments.destroy_deployment(deployment)

      assert reason == "Mock DNS could not be reached: timeout"

      assert {:ok, %{status: :running, external_id: "ext_123", error_message: nil}} =
               Deployments.get_deployment(deployment.id)

      assert {:ok, %{provider_record_id: "rec_app"}} =
               Homelab.Networking.get_dns_record(record.id)
    end

    test "keeps the row and marks it failed when undeploy fails" do
      deployment = insert(:deployment, status: :running, external_id: "ext_123")

      Homelab.Mocks.Orchestrator
      |> expect(:undeploy, fn "ext_123" -> {:error, :boom} end)

      assert {:error, {:undeploy_failed, :boom}} =
               Deployments.destroy_deployment(deployment)

      assert {:ok, kept} = Deployments.get_deployment(deployment.id)
      assert kept.status == :failed
      assert kept.error_message =~ "Undeploy failed"
    end
  end

  describe "deploy_now/1" do
    test "creates deployment and deploys it" do
      tenant = insert(:tenant)
      template = insert(:app_template)

      Homelab.Mocks.Orchestrator
      |> expect(:deploy, fn _spec -> {:ok, "container_456"} end)

      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_dns"}} end)

      attrs = %{
        tenant_id: tenant.id,
        app_template_id: template.id,
        domain: "myapp.tenant.homelab.local"
      }

      assert {:ok, deployment} = Deployments.deploy_now(attrs)
      assert deployment.status == :deploying
      assert deployment.external_id == "container_456"
    end

    test "returns error when creation fails" do
      assert {:error, _changeset} = Deployments.deploy_now(%{})
    end

    # `Infrastructure.ensure_traefik/0` is a `with` with no `else`, so it returns
    # whatever any clause returned — including `Docker.Network.ensure/1`'s own shapes.
    # A `case` matching only the three expected returns raises `CaseClauseError`, and
    # unlike the saga's ingress step this call sits inside no rescue at all: it would
    # come out of `deploy_now/1` at the controller or LiveView, failing a deploy the
    # orchestrator would otherwise have completed.
    test "an unexpected return from ensure_traefik does not fail the deploy" do
      tenant = insert(:tenant)
      template = insert(:app_template)

      Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:error, :enoent, :extra} end)

      Homelab.Mocks.Orchestrator
      |> expect(:deploy, fn _spec -> {:ok, "container_weird"} end)

      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_dns"}} end)

      attrs = %{
        tenant_id: tenant.id,
        app_template_id: template.id,
        domain: "weird.tenant.homelab.local"
      }

      assert {:ok, deployment} = Deployments.deploy_now(attrs)
      assert deployment.external_id == "container_weird"

      assert Enum.any?(Homelab.Services.ActivityLog.recent(20), fn event ->
               event.source == "infrastructure" and
                 event.message =~ "Traefik failed: {:error, :enoent, :extra}"
             end)
    end

    test "sets status to failed when orchestrator deploy fails" do
      tenant = insert(:tenant)
      template = insert(:app_template)

      Homelab.Mocks.Orchestrator
      |> expect(:deploy, fn _spec -> {:error, "image not found"} end)

      attrs = %{
        tenant_id: tenant.id,
        app_template_id: template.id,
        domain: "fail.tenant.homelab.local"
      }

      assert {:error, "image not found"} = Deployments.deploy_now(attrs)

      [deployment] = Deployments.list_deployments()
      assert deployment.status == :failed
    end
  end

  describe "change_deployment/2" do
    test "returns a changeset" do
      deployment = insert(:deployment)
      changeset = Deployments.change_deployment(deployment, %{status: :running})
      assert %Ecto.Changeset{} = changeset
    end
  end

  describe "deploy_now/1 spec build failure" do
    test "sets status to failed when required env vars are missing" do
      tenant = insert(:tenant)
      template = insert(:app_template, required_env: ["MUST_HAVE_KEY"])

      attrs = %{
        tenant_id: tenant.id,
        app_template_id: template.id
      }

      assert {:error, {:missing_required_env, ["MUST_HAVE_KEY"]}} = Deployments.deploy_now(attrs)

      [deployment] = Deployments.list_deployments()
      assert deployment.status == :failed
      assert deployment.error_message =~ "missing_required_env"
    end
  end

  describe "deploy_now/1 without domain" do
    test "deploys successfully without triggering domain or DNS hooks" do
      tenant = insert(:tenant)
      template = insert(:app_template)

      Homelab.Mocks.Orchestrator
      |> expect(:deploy, fn _spec -> {:ok, "container_no_domain"} end)

      attrs = %{
        tenant_id: tenant.id,
        app_template_id: template.id,
        domain: nil
      }

      assert {:ok, deployment} = Deployments.deploy_now(attrs)
      assert deployment.status == :deploying
      assert deployment.external_id == "container_no_domain"
    end
  end

  describe "recreate_deployment/1" do
    # It used to undeploy first and only THEN deploy -- and deploy/1 pulls the image
    # before it creates. So the workload was removed and the app stayed down for the
    # whole image download, on every config save. deploy/1 already converges (Swarm
    # rolls the spec onto the live service; DockerEngine replaces the container), so
    # the teardown bought nothing and cost minutes.
    #
    # Mox is strict: undeploy is not stubbed, so if the code calls it this test fails.
    setup :release_orchestrator

    test "converges the live workload instead of tearing it down first" do
      deployment = insert(:deployment, status: :running, external_id: "old-123")

      Homelab.Mocks.Orchestrator
      |> expect(:deploy, fn _spec -> {:ok, "new-456"} end)

      assert {:ok, %Release{} = release} = Deployments.recreate_deployment(deployment)
      assert ReleaseRunner.run(release.id, owner: "t") == :ok
      recreated = Deployments.get_deployment!(deployment.id)

      # DockerEngine hands back a new container id on converge; recording it is what
      # keeps logs/stop/reconcile from chasing a container that no longer exists.
      assert recreated.external_id == "new-456"

      # It never stopped, so it is still running -- not :deploying, which would start
      # the reconciler's deploy-timeout clock on a healthy app.
      assert recreated.status == :running
    end

    test "a stopped deployment still deploys (nothing to converge onto)" do
      deployment = insert(:deployment, status: :stopped, external_id: nil)

      Homelab.Mocks.Orchestrator
      |> expect(:deploy, fn _spec -> {:ok, "fresh-1"} end)

      assert {:ok, %Release{} = release} = Deployments.recreate_deployment(deployment)
      assert ReleaseRunner.run(release.id, owner: "t") == :ok

      recreated = Deployments.get_deployment!(deployment.id)
      assert recreated.external_id == "fresh-1"
      assert recreated.status == :deploying
    end
  end

  describe "start_deployment/1 spec build failure" do
    # Nothing was deployed or planned, so the row stays as the operator left it and the
    # reason goes back to the caller.
    test "is refused with the build's reason before anything is planned" do
      template = insert(:app_template, required_env: ["NEEDED_VAR"])

      deployment =
        insert(:deployment, status: :stopped, app_template: template, env_vars: [])

      assert {:error, {:missing_required_env, ["NEEDED_VAR"]}} =
               Deployments.start_deployment(deployment)

      assert Deployments.get_deployment!(deployment.id).status == :stopped
      assert Releases.driving_release(deployment.id) == nil
    end
  end

  describe "transition_status/4 (guarded compare-and-set)" do
    test "applies the transition when the row is in an allowed from-state" do
      deployment = insert(:deployment, status: :deploying)

      assert {:ok, updated} =
               Deployments.transition_status(deployment, :running, [:pending, :deploying])

      assert updated.status == :running
    end

    test "is a no-op when the current status is not in from-states" do
      deployment = insert(:deployment, status: :running)

      assert {:noop, current} =
               Deployments.transition_status(deployment, :deploying, [:pending])

      assert current.status == :running
    end

    test "records error and external_id via opts" do
      deployment = insert(:deployment, status: :deploying)

      assert {:ok, updated} =
               Deployments.transition_status(deployment, :failed, [:deploying],
                 error: "boom",
                 external_id: "ext_1"
               )

      assert updated.status == :failed
      assert updated.error_message == "boom"
      assert updated.external_id == "ext_1"
    end
  end

  describe "deploy_now/1 race with the event stream" do
    test "a :running written mid-deploy is not clobbered back to :deploying" do
      tenant = insert(:tenant)
      template = insert(:app_template)

      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_dns"}} end)

      # Simulate the Docker `start`/health event landing while deploy/1 is still
      # in flight: the row is advanced to :running before deploy/1 returns.
      Homelab.Mocks.Orchestrator
      |> expect(:deploy, fn _spec ->
        [dep] = Deployments.list_deployments()
        {:ok, _} = Deployments.transition_status(dep, :running, [:pending, :deploying])
        {:ok, "container_race"}
      end)

      attrs = %{
        tenant_id: tenant.id,
        app_template_id: template.id,
        domain: "race.tenant.homelab.local"
      }

      assert {:ok, deployment} = Deployments.deploy_now(attrs)
      # The guarded write must NOT have demoted it back to :deploying...
      assert deployment.status == :running
      # ...and the container id is still persisted even though the guard no-op'd.
      assert deployment.external_id == "container_race"
    end
  end

  describe "publish_deployment/1 and unpublish_deployment/1" do
    # These act on the WORKLOAD's membership of the network its Traefik label names.
    test "an ingress-published deployment attaches/detaches its own container" do
      tenant = insert(:tenant, slug: "acme")
      template = insert(:app_template, slug: "blog")

      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          domain: "blog.acme.test",
          external_id: "container-abc"
        )

      route_network = "homelab_route_#{deployment.id}"

      Homelab.Mocks.Orchestrator
      |> stub(:get_service, fn "container-abc" ->
        {:ok, %{id: "container-abc", labels: %{"traefik.docker.network" => route_network}}}
      end)
      |> expect(:publish, fn "container-abc", ^route_network -> :ok end)
      |> expect(:unpublish, fn "container-abc", ^route_network -> :ok end)

      assert :ok = Deployments.publish_deployment(deployment)
      assert :ok = Deployments.unpublish_deployment(deployment)
    end

    test "a no-domain deployment is never published; unpublish is a safe detach" do
      deployment = insert(:deployment, domain: nil, external_id: "container-xyz")

      # publish: no domain → no orchestrator call.
      assert :ok = Deployments.publish_deployment(deployment)

      # unpublish: always detaches (idempotent), so it DOES call the orchestrator.
      Homelab.Mocks.Orchestrator
      |> stub(:get_service, fn "container-xyz" -> {:ok, %{id: "container-xyz", labels: %{}}} end)
      |> expect(:unpublish, fn "container-xyz", _network -> :ok end)

      assert :ok = Deployments.unpublish_deployment(deployment)
    end

    test "a deployment with no container is a no-op on both sides" do
      # Nothing exists to attach or detach, and calling the orchestrator with nil would
      # be a request against a container id of `nil`.
      deployment =
        insert(:deployment, domain: "nope.acme.test", external_id: nil)

      assert :ok = Deployments.publish_deployment(deployment)
      assert :ok = Deployments.unpublish_deployment(deployment)
    end

    test "a :host deployment with a domain is not proxy-published" do
      tenant = insert(:tenant, slug: "acme")
      template = insert(:app_template, slug: "game", exposure_mode: :host)

      deployment =
        insert(:deployment, tenant: tenant, app_template: template, domain: "game.acme.test")

      refute Deployments.ingress_published?(deployment)

      # publish is a no-op for a host deployment even though it has a domain.
      assert :ok = Deployments.publish_deployment(deployment)
    end
  end
end
