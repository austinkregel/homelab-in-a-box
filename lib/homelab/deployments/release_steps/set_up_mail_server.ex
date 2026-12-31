defmodule Homelab.Deployments.ReleaseSteps.SetUpMailServer do
  @moduledoc """
  Writes the settings of a mail server into its volumes, once its image is pulled and before
  its container is created. See `Homelab.Stalwart.Setup`.

  No compensation: what it writes goes with the volumes, which
  `Homelab.Deployments.FailedInstall` deletes.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.{Deployments, Stalwart}

  @impl true
  def run(_step, ctx) do
    deployment = Deployments.get_deployment!(ctx.deployment.id)

    case Stalwart.Setup.run(deployment, Stalwart.server!(deployment.id)) do
      :ok -> {:ok, %{"deployment_id" => deployment.id}}
      {:error, reason} -> {:error, Stalwart.describe(reason)}
    end
  end
end
