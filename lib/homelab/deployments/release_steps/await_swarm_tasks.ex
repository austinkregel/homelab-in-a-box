defmodule Homelab.Deployments.ReleaseSteps.AwaitSwarmTasks do
  @moduledoc """
  Waits, in a Reclaim release, for the task containers of the Swarm service that
  `:remove_swarm_service` (`ReleaseSteps.RemoveSwarmService`) removed to go, then clears
  the deployment's `external_id`.

  Swarm removes tasks asynchronously, so the service disappearing does not mean its
  containers have. The container step runs only once none is left, so two containers
  never mount the same named volumes: the Engine driver names its container
  `homelab_<tenant>_<app>` while a Swarm task is `homelab_<tenant>_<app>.1.<task-id>`, so
  nothing else would replace one with the other. The task containers are found by
  `com.docker.swarm.service.id`, the label the daemon writes itself
  (`Reclaim.task_containers/1`), and a daemon that cannot list them fails the step: an
  unanswered question is not an empty list.

  A separate step from the removal so that a wait that runs out is a failure AFTER the
  removal: the rollback then reaches `:remove_swarm_service`, whose compensation records
  that the service was not restored, and the release settles `:rollback_failed`.

  Until the tasks are gone the row keeps naming the service, because those containers are
  still the deployment's workload, and the deployment stays stranded
  (`Reclaim.stranded_among/1`) until they go. Once they are gone `external_id` is cleared,
  so the container step deploys from nothing and the row stops naming a service that no
  longer exists.

  Nothing to compensate: waiting changes nothing, and the service this waited on is the
  removal step's to account for.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Deployments
  alias Homelab.Deployments.Reclaim

  @impl true
  def run(%{resource_handle: %{"service_id" => service_id}}, ctx) do
    with :ok <- await_tasks_gone(service_id),
         :ok <- clear_external_id(ctx.deployment.id, service_id) do
      {:ok, %{"deployment_id" => ctx.deployment.id, "service_id" => service_id}}
    end
  end

  defp await_tasks_gone(service_id) do
    deadline = System.monotonic_time(:millisecond) + task_timeout_ms()
    poll_tasks(service_id, deadline)
  end

  defp poll_tasks(service_id, deadline) do
    case Reclaim.task_containers(service_id) do
      {:ok, []} ->
        :ok

      {:ok, containers} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:tasks_still_running, service_id, Enum.map(containers, & &1["Id"])}}
        else
          Process.sleep(task_interval_ms())
          poll_tasks(service_id, deadline)
        end

      {:error, reason} ->
        {:error, {:task_check_failed, service_id, reason}}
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
