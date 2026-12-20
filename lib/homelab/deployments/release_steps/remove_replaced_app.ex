defmodule Homelab.Deployments.ReleaseSteps.RemoveReplacedApp do
  @moduledoc """
  Deletes an app that the release deployed another in place of: its container, its
  deployment, and the volumes that hold only its data (`Storage.own_volumes/1`). A volume
  another app mounts, one it borrowed, and folders on the host stay.

  Planned per replaced app, after the new ones are healthy and have their address and
  before `:verify_public_url`. Nothing after it can roll the release back, so a release
  that fails has deleted nothing. The step is advisory: an app it cannot delete keeps
  running, and the release goes on.

  The volumes are written to the step before the container goes, because the deployment is
  what says which they are. A run that was cut short finishes from there.

  A volume Docker will not delete does not fail the step: the app is gone by then. It is
  named in the step's note and in the Activity log.

  ## No compensation

  Nothing brings the app back. A release rolled back after this step, which only an
  operator can cause, fails its rollback here and keeps the new apps.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.{Deployments, Storage}
  alias Homelab.Deployments.Releases
  alias Homelab.Services.ActivityLog

  @impl true
  def run(%{resource_handle: %{"deployment_id" => id} = handle} = step, ctx) do
    with {:ok, volumes} <- delete_app(Deployments.get_deployment(id), step, ctx) do
      kept =
        for volume <- volumes, {:error, reason} <- [Storage.delete_volume(volume)], do: reason

      report(kept, handle["app"], step, ctx)

      {:ok, Map.merge(handle, %{"volumes" => volumes, "volumes_kept" => length(kept)})}
    end
  end

  defp delete_app({:ok, deployment}, step, ctx) do
    volumes = Storage.own_volumes(deployment)
    Releases.record_step_handle(step, %{"volumes" => volumes}, lease: ctx[:lease_owner])

    case Deployments.destroy_deployment(deployment) do
      {:ok, _} -> {:ok, volumes}
      {:error, reason} -> {:error, {:replaced_app_not_deleted, deployment.id, reason}}
    end
  end

  defp delete_app({:error, :not_found}, %{resource_handle: handle}, _ctx),
    do: {:ok, handle["volumes"] || []}

  defp report([], app, _step, ctx),
    do: ActivityLog.info("deploy", "Deleted #{app} and its volumes", about(ctx))

  defp report(kept, app, step, ctx) do
    note = "Not every volume of #{app} was deleted. #{Enum.join(kept, " ")}"
    ActivityLog.error("deploy", note, about(ctx))
    Releases.record_step_note(step, note, lease: ctx[:lease_owner])
  end

  defp about(%{deployment: %{id: id}}), do: %{deployment_id: id}
  defp about(_ctx), do: %{}

  @impl true
  def compensate(%{resource_handle: handle}, _ctx),
    do: {:error, {:replaced_app_not_restored, handle["app"]}}
end
