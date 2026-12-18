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

      assert [entry] = Reclaim.stranded()
      assert entry.service_id == @service_id
      assert entry.service_name == "homelab_identity_authair-redis"
      assert [container] = entry.containers
      assert container["Id"] == "15135c2e831a"
    end

    test "is empty while Swarm is still the active orchestrator" do
      # Nothing is stranded then — the driver that owns these workloads is in charge.
      Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerSwarm)

      assert Reclaim.stranded() == []
    end

    test "a plain Engine daemon is not an error" do
      # `/services` on a non-manager answers 503 "this node is not a swarm manager". That is
      # the ordinary case for most installs and must not surface as a failure.
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts -> {:error, {:http_error, 503, "not a swarm manager"}}
      end)

      assert Reclaim.stranded() == []
    end

    test "a deployment whose external_id is a real container is left alone" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services", _opts -> {:ok, services_response()}
      end)

      {:ok, _} =
        Deployments.update_deployment(
          Deployments.get_deployment!(hd(Homelab.Repo.all(Homelab.Deployments.Deployment)).id),
          %{external_id: "a-real-container-id"}
        )

      assert Reclaim.stranded() == []
    end
  end

  describe "reclaim/1" do
    test "removes the service, waits for the task, then plans the release that redeploys" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> id, _opts ->
        send(test_pid, {:service_removed, id})
        {:ok, %{}}
      end)

      # First poll still sees the task, second does not — the window this exists to close.
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/json?all=true&filters=" <> _rest, _opts ->
          n = Agent.get_and_update(counter, &{&1, &1 + 1})
          if n == 0, do: {:ok, [task_container()]}, else: {:ok, []}

        _path, _opts ->
          {:ok, %{}}
      end)

      deployment =
        Deployments.get_deployment!(hd(Homelab.Repo.all(Homelab.Deployments.Deployment)).id)

      # Mox is strict and nothing stubs the orchestrator's deploy: the re-deploy is the
      # release's, which runs after this returns.
      assert {:ok, %Release{plan: %{"kind" => "start"}} = release} = Reclaim.reclaim(deployment)

      assert_received {:service_removed, @service_id}
      assert release.deployment_id == deployment.id
      assert Releases.driving_release(deployment.id).id == release.id
      assert Deployments.get_deployment!(deployment.id).external_id == nil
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

    # The check passed, then something changed while the task was going: here an adoption
    # planned for the deployment during the wait. The service is gone by then, so the
    # row says the re-deploy was not planned rather than still naming the service.
    test "a re-deploy refused after the service is gone marks the deployment failed", ctx do
      stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> _id, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/json?all=true&filters=" <> _rest, _opts ->
          {:ok, _} =
            Releases.plan_release(ctx.deployment, [%{type: :adopt_container}],
              plan: %{"kind" => "adoption"}
            )

          {:ok, []}
      end)

      assert {:error, {:redeploy_failed, {:release_in_flight, _}}} =
               Reclaim.reclaim(Deployments.get_deployment!(ctx.deployment.id))

      row = Deployments.get_deployment!(ctx.deployment.id)
      assert {row.status, row.external_id} == {:failed, nil}
      assert row.error_message =~ "Its Swarm service was removed"
    end

    test "a service that cannot be removed does NOT fall through to a deploy" do
      # The two-writer case: the swarm task keeps running and a second container mounts the
      # same named volumes. Refusing to deploy is the only safe answer.
      stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> _id, _opts ->
        {:error, {:http_error, 500, "daemon on fire"}}
      end)

      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> flunk("must not deploy while the swarm service is up") end)

      deployment =
        Deployments.get_deployment!(hd(Homelab.Repo.all(Homelab.Deployments.Deployment)).id)

      assert {:error, {:service_removal_failed, @service_id, _reason}} =
               Reclaim.reclaim(deployment)

      # Still pointing at the service, so it is still reported as stranded rather than lost.
      assert Deployments.get_deployment!(deployment.id).external_id == @service_id
    end

    test "a task that never stops is refused rather than raced" do
      stub(Homelab.Mocks.DockerClient, :delete, fn "/services/" <> _id, _opts -> {:ok, %{}} end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/containers/json?all=true&filters=" <> _rest, _opts -> {:ok, [task_container()]}
        _path, _opts -> {:ok, %{}}
      end)

      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> flunk("must not deploy while a task container is alive") end)

      deployment =
        Deployments.get_deployment!(hd(Homelab.Repo.all(Homelab.Deployments.Deployment)).id)

      assert {:error, {:tasks_still_running, @service_id, _ids}} = Reclaim.reclaim(deployment)
    end

    test "a deployment with no external_id has nothing to reclaim" do
      assert {:error, :nothing_to_reclaim} =
               Reclaim.reclaim(%Homelab.Deployments.Deployment{external_id: nil})
    end
  end
end
