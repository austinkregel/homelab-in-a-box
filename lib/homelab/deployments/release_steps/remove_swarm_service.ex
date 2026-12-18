defmodule Homelab.Deployments.ReleaseSteps.RemoveSwarmService do
  @moduledoc """
  Removes the Swarm service a stranded deployment is still running under, in a Reclaim
  release (`Deployments.reclaim_release/1`).

  Planned after the release's `:pull_image` step and before `:await_swarm_tasks`
  (`ReleaseSteps.AwaitSwarmTasks`), which waits for the service's task containers to go
  before the container step runs. The image is on the Engine host before the service is
  removed, so a pull that fails fails the release with the service still running.

  The service is removed with `DELETE /services/<id>` rather than through the
  orchestrator behaviour: the active driver is Engine, whose `undeploy/1` would issue
  `DELETE /containers/<service-id>` and 404.

  ## No compensation

  Nothing re-creates the Swarm service. A release that fails after this step, including
  one whose task containers never stop, cannot give the deployment back what was running
  before it, so `compensate/2` fails with `{:swarm_service_not_restored, service_id}`: the
  step is recorded `:compensation_failed` with that reason, and the release settles
  `:rollback_failed`.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Docker.Client

  @impl true
  def run(%{resource_handle: %{"service_id" => service_id}}, ctx) do
    with :ok <- remove_service(service_id) do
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
end
