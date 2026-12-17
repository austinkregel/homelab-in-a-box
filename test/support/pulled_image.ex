defmodule Homelab.Test.PulledImage do
  @moduledoc """
  A release whose `:pull_image` step has completed for a deployment, for running that
  deployment's container step on its own. A container step deploys only the image its
  release pulled (`ReleaseSteps.PullImage.pulled/2`).
  """

  alias Homelab.Deployments
  alias Homelab.Deployments.{Releases, SpecBuilder}

  @doc """
  Plans a release for `deployment` holding one completed `:pull_image` step that pulled
  the deployment's current image as `image_id`.
  """
  def release(deployment, image_id \\ "sha256:pulled") do
    %{image: image} = SpecBuilder.image_spec(Deployments.with_associations(deployment))

    {:ok, release} =
      Releases.plan_release(deployment, [
        %{type: :pull_image, resource_handle: %{"deployment_id" => deployment.id}}
      ])

    [step] = release.steps

    {:ok, _} =
      Releases.transition_step(step, :completed, [:pending],
        handle: %{"deployment_id" => deployment.id, "image" => image, "image_id" => image_id}
      )

    Releases.get_release(release.id)
  end
end
