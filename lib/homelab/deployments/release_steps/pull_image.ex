defmodule Homelab.Deployments.ReleaseSteps.PullImage do
  @moduledoc """
  Puts one deployment's image on the host before the release replaces anything.

  Every release plans one of these in its `:prepare` stage for each container it
  deploys: the app and each companion, or the donor and each child of a netns stack.
  A release that replaces several containers would otherwise find out that a later
  image cannot be pulled only after it had replaced the earlier ones: a companion
  re-created under an app that then fails, or a donor re-created under children it cuts
  off from its namespace. A pull that fails here fails the release with the image and
  the reason, and nothing has been stopped or replaced.

  The pull is `orchestrator.pull/1`, the one `deploy/1` starts with, and it means the
  same thing when it fails (`Homelab.Deployments.ImageOrigin`). The image comes from
  `SpecBuilder.image_spec/1`, which needs no donor container, so a stack whose donor
  is not running is pulled the same way.

  The handle records the image and what `pull/1` identified it by (an image id on Docker
  Engine, a digest-pinned reference on Docker Swarm; see
  `Homelab.Behaviours.Orchestrator.pull/1`). The deployment's container
  step deploys that image (`pulled/2`) without pulling again, so a registry that fails
  after this step cannot fail the release once it has started replacing containers.

  No compensation: an image on the host is nothing the release has to give back.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Deployments
  alias Homelab.Deployments.{Releases, SpecBuilder}
  alias Homelab.Deployments.ReleaseSteps.DeployContainer

  @impl true
  def run(step, ctx) do
    deployment = load_target(step, ctx)
    %{image: image} = image_spec = SpecBuilder.image_spec(deployment)

    case orchestrator().pull(image_spec) do
      # The runner stores this as the step's whole handle, so it names the deployment
      # again: the lease set and the timeline read `deployment_id` from it.
      {:ok, image_id} ->
        {:ok, %{"deployment_id" => deployment.id, "image" => image, "image_id" => image_id}}

      {:error, reason} ->
        DeployContainer.mark_failed(deployment, reason)
        {:error, {:image_not_pulled, deployment.id, reason}}
    end
  end

  @doc """
  The image `release` pulled for `deployment_id`, from its completed `:pull_image` step:
  `{:ok, %{image: ref, image_id: pulled}}`, `pulled` being what `pull/1` returned.

  `{:error, {:image_not_pulled_by_release, deployment_id}}` when the release has no such
  step, or it has not completed: a container step with nothing pulled before it is a
  plan that would replace a container before knowing its image can be had.
  """
  def pulled(nil, deployment_id), do: {:error, {:image_not_pulled_by_release, deployment_id}}

  def pulled(release, deployment_id) do
    release.id
    |> Releases.get_release()
    |> Map.fetch!(:steps)
    |> Enum.find(
      &(&1.type == :pull_image and &1.status == :completed and
          &1.resource_handle["deployment_id"] == deployment_id)
    )
    |> case do
      %{resource_handle: %{"image" => image, "image_id" => image_id}} ->
        {:ok, %{image: image, image_id: image_id}}

      _ ->
        {:error, {:image_not_pulled_by_release, deployment_id}}
    end
  end

  defp load_target(step, ctx) do
    case Map.get(step.resource_handle, "deployment_id") do
      nil -> Deployments.get_deployment!(ctx.deployment.id)
      id -> Deployments.get_deployment!(id)
    end
  end

  defp orchestrator, do: Homelab.Config.orchestrator()
end
