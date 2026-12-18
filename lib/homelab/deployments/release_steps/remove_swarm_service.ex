defmodule Homelab.Deployments.ReleaseSteps.RemoveSwarmService do
  @moduledoc """
  Removes the Swarm service a stranded deployment is still running under, in a Reclaim
  release (`Deployments.reclaim_release/1`), and waits for its task containers to go.

  Planned after the release's `:pull_image` step and before its container step. The
  image is on the Engine host before the service is removed, so a pull that fails fails
  the release with the service still running. The container step runs only once no task
  container is left, so two containers never mount the same named volumes: the Engine
  driver names its container `homelab_<tenant>_<app>` while a Swarm task is
  `homelab_<tenant>_<app>.1.<task-id>`, so nothing else would replace one with the other.

  The service is removed with `DELETE /services/<id>` rather than through the
  orchestrator behaviour: the active driver is Engine, whose `undeploy/1` would issue
  `DELETE /containers/<service-id>` and 404. The task containers are found by
  `com.docker.swarm.service.id`, the label the daemon writes itself
  (`Reclaim.task_containers/1`).

  Once the tasks are gone the deployment's `external_id` is cleared, so the container step
  deploys from nothing and the row stops naming a service that no longer exists.

  ## No compensation

  Nothing re-creates the Swarm service. A release that fails after this step cannot
  give the deployment back what was running before it, so `compensate/2` fails with
  `{:swarm_service_not_restored, service_id}`: the step is recorded
  `:compensation_failed` with that reason, and the release settles `:rollback_failed`.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Deployments
  alias Homelab.Deployments.Reclaim
  alias Homelab.Docker.Client

  @impl true
  def run(%{resource_handle: %{"service_id" => service_id}}, ctx) do
    with :ok <- remove_service(service_id),
         :ok <- await_tasks_gone(service_id),
         :ok <- clear_external_id(ctx.deployment.id, service_id) do
      {:ok, %{"deployment_id" => ctx.deployment.id, "service_id" => service_id}}
    end
  end

  @impl true
  def compensate(%{resource_handle: %{"service_id" => service_id}}, _ctx),
    do: {:error, {:swarm_service_not_restored, service_id}}

  defp remove_service(service_id) do
    case Client.delete("/services/#{service_id}") do
      {:ok, _} -> :ok
      # Already gone. The goal is "this service is not running", and it is not.
      {:error, {:not_found, _}} -> :ok
      {:error, {:http_error, 404, _}} -> :ok
      {:error, reason} -> {:error, {:service_removal_failed, service_id, reason}}
    end
  end

  # Swarm removes tasks asynchronously, so the service disappearing does not mean the
  # container has.
  defp await_tasks_gone(service_id) do
    deadline = System.monotonic_time(:millisecond) + task_timeout_ms()
    poll_tasks(service_id, deadline)
  end

  defp poll_tasks(service_id, deadline) do
    case Reclaim.task_containers(service_id) do
      [] ->
        :ok

      containers ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:tasks_still_running, service_id, Enum.map(containers, & &1["Id"])}}
        else
          Process.sleep(task_interval_ms())
          poll_tasks(service_id, deadline)
        end
    end
  end

  # Only while the row still names the service: a re-run after a crash finds it cleared.
  defp clear_external_id(deployment_id, service_id) do
    case Deployments.get_deployment!(deployment_id) do
      %{external_id: ^service_id} = deployment ->
        case Deployments.update_deployment(deployment, %{external_id: nil}) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:external_id_not_cleared, deployment_id, reason}}
        end

      _cleared ->
        :ok
    end
  end

  defp task_timeout_ms, do: Application.get_env(:homelab, :reclaim_task_timeout_ms, 60_000)
  defp task_interval_ms, do: Application.get_env(:homelab, :reclaim_task_interval_ms, 1_000)
end
