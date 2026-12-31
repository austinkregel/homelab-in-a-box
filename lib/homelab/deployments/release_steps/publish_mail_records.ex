defmodule Homelab.Deployments.ReleaseSteps.PublishMailRecords do
  @moduledoc """
  Publishes the MX and SRV records of a mail server's domain, once the server has its
  certificate. See `Homelab.Stalwart.Records`.

  Whose records are there is looked up again, because it is minutes after the install was
  accepted.

  No compensation: `Homelab.Deployments.FailedInstall` deletes what the app has at the
  provider, which covers a run that published some of them.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.{Repo, Stalwart}

  @impl true
  def run(_step, ctx) do
    server = ctx.deployment.id |> Stalwart.server!() |> Repo.preload(:deployment)

    case Stalwart.Records.publish(server) do
      :ok -> {:ok, %{"deployment_id" => ctx.deployment.id, "domain" => server.domain}}
      {:error, reason} -> {:error, Stalwart.describe(reason)}
    end
  end
end
