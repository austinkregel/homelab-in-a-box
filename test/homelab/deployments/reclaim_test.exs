defmodule Homelab.Deployments.ReclaimTest do
  @moduledoc """
  Deployments stranded by switching the orchestrator off Swarm.

  Grounded in a real case on kratos: `homelab_identity_authair-redis.1.rn5tdqtj3oix74vlqo868cphd`
  running happily, carrying only `com.docker.swarm.*` labels, while the deployment holding
  its service id was marked `:failed` with "Container not found".
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{Reclaim, Release, Releases}

  @moduletag :capture_log

  setup :verify_on_exit!

  @service_id "g80c1na7x6snxs3j1p5qeqdr2"
  @task_id "rn5tdqtj3oix74vlqo868cphd"

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerEngine)
    Application.put_env(:homelab, :reclaim_task_interval_ms, 1)
    Application.put_env(:homelab, :reclaim_task_timeout_ms, 50)

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, Homelab.Mocks.Orchestrator)
      Application.delete_env(:homelab, :reclaim_task_interval_ms)
      Application.delete_env(:homelab, :reclaim_task_timeout_ms)
    end)

    deployment =
      insert(:deployment,
        app_template: insert(:app_template, slug: "authair-redis", name: "Redis"),
        external_id: @service_id,
        status: :failed
      )

    %{deployment: deployment}
  end

  defp task_container do
    %{
      "Id" => "15135c2e831a",
      "Names" => ["/homelab_identity_authair-redis.1.#{@task_id}"],
      "Labels" => %{
        "com.docker.swarm.service.id" => @service_id,
        "com.docker.swarm.service.name" => "homelab_identity_authair-redis"
      }
    }
  end

  defp refuse_service_removal do
    stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> _id, _opts ->
      flunk("the swarm service must not be removed when the re-deploy would be refused")
    end)
  end

  # The row still names the service, as it did before, so Settings still lists it as
  # stranded; and nothing was planned for it.
  defp assert_untouched(deployment, driving_release_id \\ nil) do
    row = Deployments.get_deployment!(deployment.id)

    assert {row.status, row.external_id, row.error_message} ==
             {deployment.status, @service_id, deployment.error_message}

    assert (Releases.driving_release(row.id) || %{id: nil}).id == driving_release_id
  end

  defp services_response,
    do: [%{"ID" => @service_id, "Spec" => %{"Name" => "homelab_identity_authair-redis"}}]

  describe "stranded/0" do
    test "finds a deployment whose external_id is a live swarm service" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts -> {:ok, services_response()}
        "/containers/json?all=true&filters=" <> _rest, _opts -> {:ok, [task_container()]}
      end)

      assert {:ok, [entry]} = Reclaim.stranded()
      assert entry.service_id == @service_id
      assert entry.service_name == "homelab_identity_authair-redis"
      assert [container] = entry.containers
      assert container["Id"] == "15135c2e831a"
    end

    test "is empty while Swarm is still the active orchestrator" do
      # Nothing is stranded then — the driver that owns these workloads is in charge.
      Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerSwarm)

      assert Reclaim.stranded() == {:ok, []}
    end

    test "a plain Engine daemon is not an error" do
      # `/services` on a non-manager answers 503 "this node is not a swarm manager". That is
      # the ordinary case for most installs and must not surface as a failure.
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts -> {:error, {:http_error, 503, "not a swarm manager"}}
      end)

      assert Reclaim.stranded() == {:ok, []}
    end

    test "a deployment whose external_id is a real container is left alone" do
      # No Swarm task container carries its id either.
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts -> {:ok, services_response()}
        "/containers/json?all=true&filters=" <> _rest, _opts -> {:ok, []}
      end)

      {:ok, _} =
        Deployments.update_deployment(
          Deployments.get_deployment!(hd(Homelab.Repo.all(Homelab.Deployments.Deployment)).id),
          %{external_id: "a-real-container-id"}
        )

      assert Reclaim.stranded() == {:ok, []}
    end
  end

  describe "reclaim/1" do
    # The removal is the release's, between its pull and its container step; see
    # `ReclaimReleaseTest` for the release run end to end.
    test "plans the release that pulls, removes the service and redeploys, removing nothing",
         ctx do
      refuse_service_removal()

      # Mox is strict and nothing stubs the orchestrator's pull or deploy: both are the
      # release's, which runs after this returns.
      assert {:ok, %Release{plan: %{"kind" => "reclaim"}} = release} =
               Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))

      types = Enum.map(release.steps, & &1.type)
      pull = Enum.find_index(types, &(&1 == :pull_image))
      removal = Enum.find_index(types, &(&1 == :remove_swarm_service))
      deploy = Enum.find_index(types, &(&1 == :app_container))
      assert pull < removal and removal < deploy

      assert Enum.at(release.steps, removal).resource_handle == %{"service_id" => @service_id}
      assert release.deployment_id == ctx.deployment.id
      assert Releases.driving_release(ctx.deployment.id).id == release.id
      assert Deployments.get_deployment!(ctx.deployment.id).external_id == @service_id
    end

    # Removing the service is the outage. A re-deploy that start_deployment/1 would refuse
    # is refused before it, so the Swarm task keeps serving and the row keeps naming it.
    test "a spec that cannot be built is refused before the service is removed", ctx do
      ctx.deployment.app_template
      |> Ecto.Changeset.change(required_env: ["API_KEY"])
      |> Homelab.Repo.update!()

      refuse_service_removal()

      assert {:error, {:redeploy_refused, {:missing_required_env, ["API_KEY"]}}} =
               Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))

      assert_untouched(ctx.deployment)
    end

    test "a netns donor that is gone is refused before the service is removed", ctx do
      donor = insert(:deployment, external_id: nil)

      ctx.deployment
      |> Ecto.Changeset.change(network_parent_id: donor.id)
      |> Homelab.Repo.update!()

      refuse_service_removal()

      assert {:error, {:redeploy_refused, {:netns_donor_not_running, donor_id}}} =
               Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))

      assert donor_id == donor.id
      assert_untouched(ctx.deployment)
    end

    test "an adoption in flight on the deployment is refused before the service is removed",
         ctx do
      {:ok, adoption} =
        Releases.plan_release(ctx.deployment, [%{type: :adopt_container}],
          plan: %{"kind" => "adoption"}
        )

      refuse_service_removal()

      assert {:error, {:redeploy_refused, {:release_in_flight, id}}} =
               Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))

      assert id == ctx.deployment.id
      assert Releases.get_release(adoption.id).status == :planning
      assert_untouched(ctx.deployment, adoption.id)
    end

    test "a release rolling back on the deployment is refused before the service is removed",
         ctx do
      {:ok, release} = Releases.plan_release(ctx.deployment, [%{type: :app_container}])
      {:ok, _} = Releases.transition_release(release, :rolling_back, [:planning])

      refuse_service_removal()

      assert {:error, {:redeploy_refused, {:release_in_flight, _}}} =
               Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))

      assert Releases.get_release(release.id).status == :rolling_back
      assert_untouched(ctx.deployment, release.id)
    end

    test "a deployment that is a companion in another release is refused before removal",
         ctx do
      app = insert(:deployment, external_id: "app-container")

      {:ok, release} =
        Releases.plan_release(app, [
          %{
            type: :dependency_container,
            resource_handle: %{"deployment_id" => ctx.deployment.id}
          },
          %{type: :app_container}
        ])

      refuse_service_removal()

      assert {:error, {:redeploy_refused, {:release_in_flight, _}}} =
               Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))

      assert Releases.get_release(release.id).status == :planning
      assert_untouched(ctx.deployment, release.id)
    end

    # A reclaim in flight holds the deployment: nothing else can be planned for it until
    # it settles. The adoption planner asks the same question `plan_release/3` enforces.
    test "an adoption cannot be planned while a reclaim is in flight", ctx do
      refuse_service_removal()

      assert {:ok, reclaim} = Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))
      assert Releases.get_active_release(ctx.deployment.id).id == reclaim.id

      assert {:error, %Ecto.Changeset{errors: [deployment_id: {_, constraint}]}} =
               Releases.plan_release(ctx.deployment, [%{type: :adopt_container}],
                 plan: %{"kind" => "adoption"}
               )

      assert constraint[:constraint_name] == "releases_one_active_per_deployment"
    end

    test "a deployment with no external_id has nothing to reclaim" do
      assert {:error, :nothing_to_reclaim} =
               Reclaim.reclaim(%Homelab.Deployments.Deployment{external_id: nil})
    end
  end
end
