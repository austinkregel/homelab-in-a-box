defmodule Homelab.Deployments.ReleaseSteps.PullImage do
  @moduledoc """
  Puts one deployment's image on the host before the release replaces anything.

  A netns stack release plans one of these per member, donor and children, ahead of
  the donor's container step. Re-creating the donor cuts every running child off from
  the namespace it joined: Docker keeps the child running, with only a loopback
  interface. So the release has to know that every image in the stack can be pulled
  while the donor and its children are still the ones running. A pull that fails here
  fails the release with the image and the reason, and nothing in the stack has been
  stopped or replaced.

  The pull is `orchestrator.pull/1`, the one `deploy/1` starts with, and it means the
  same thing when it fails (`Homelab.Deployments.ImageOrigin`). The image comes from
  `SpecBuilder.image_spec/1`, which needs no donor container, so a stack whose donor
  is not running is pulled the same way.

  No compensation: an image on the host is nothing the release has to give back.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Deployments
  alias Homelab.Deployments.ReleaseSteps.DeployContainer
  alias Homelab.Deployments.SpecBuilder

  @impl true
  def run(step, ctx) do
    deployment = load_target(step, ctx)
    %{image: image} = image_spec = SpecBuilder.image_spec(deployment)

    case orchestrator().pull(image_spec) do
      # The runner stores this as the step's whole handle, so it names the deployment
      # again: the lease set and the timeline read `deployment_id` from it.
      :ok ->
        {:ok, %{"deployment_id" => deployment.id, "image" => image}}

      {:error, reason} ->
        DeployContainer.mark_failed(deployment, reason)
        {:error, {:image_not_pulled, deployment.id, reason}}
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
