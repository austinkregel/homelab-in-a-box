defmodule Homelab.Deployments.ReleaseSteps.PublishMailRecords do
  @moduledoc """
  Publishes the MX and SRV records of a mail server's domain, once the server has its
  certificate, and deletes the ones of an address it had before. See
  `Homelab.Stalwart.Records`.

  Whose records are there is looked up again, because it is minutes after the install or the
  new address was accepted.

  Skipped while HIAB published them for the address the app has, so a release that changes
  nothing about them does not need the DNS provider.

  No compensation: `Homelab.Deployments.FailedInstall` deletes what the app has at the
  provider, which covers a run that published some of them.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.{Repo, Stalwart}

  @impl true
  def skip?(_step, ctx) do
    server = server(ctx)

    if Stalwart.Records.up_to_date?(server),
      do: {:skip, "they are published for #{server.deployment.domain}"},
      else: :run
  end

  @impl true
  def run(_step, ctx) do
    server = server(ctx)

    case Stalwart.Records.publish(server) do
      :ok -> {:ok, %{"deployment_id" => ctx.deployment.id, "domain" => server.domain}}
      {:error, reason} -> {:error, Stalwart.describe(reason)}
    end
  end

  defp server(ctx), do: ctx.deployment.id |> Stalwart.server!() |> Repo.preload(:deployment)
end
