defmodule Homelab.Deployments.ReleaseSteps.SetUpMailServer do
  @moduledoc """
  Writes the settings of a mail server into its volumes, once its image is pulled and before
  its container is created. See `Homelab.Stalwart.Setup`.

  Skipped once they are written, whatever release wrote them.

  No compensation: the release runner compensates completed steps only, and this one leaves
  containers behind when it is stopped. `Homelab.Deployments.FailedInstall` removes those, and
  deletes the volumes.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.{Deployments, Stalwart}

  @impl true
  def skip?(_step, ctx) do
    if Stalwart.server!(ctx.deployment.id).set_up_at,
      do: {:skip, "its volumes are set up"},
      else: :run
  end

  @impl true
  def run(_step, ctx) do
    deployment = Deployments.get_deployment!(ctx.deployment.id)

    case Stalwart.Setup.run(deployment, Stalwart.server!(deployment.id)) do
      :ok -> {:ok, %{"deployment_id" => deployment.id}}
      {:error, reason} -> {:error, Stalwart.describe(reason)}
    end
  end
end
