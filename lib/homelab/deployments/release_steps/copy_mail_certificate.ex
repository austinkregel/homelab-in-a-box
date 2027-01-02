defmodule Homelab.Deployments.ReleaseSteps.CopyMailCertificate do
  @moduledoc """
  Waits for Traefik to have the certificate of a mail server's hostname, and copies it to the
  mail server. See `Homelab.Stalwart.Certificate`.

  Traefik orders it once the app's route exists, so this runs after the app is reachable. A
  certificate that does not come fails the release: a mail server without one is no use to an
  app that wants TLS.

  Skipped while the mail server has the certificate of its address. A renewed one is copied by
  `Homelab.Services.MailUpkeep`.

  No compensation: the copy goes with its volume, and Traefik keeps its own.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.{Deployments, Stalwart}

  # An order over DNS-01 waits for the provider's nameservers to have the record.
  @timeout_ms 5 * 60 * 1000

  @impl true
  def skip?(_step, ctx) do
    deployment = Deployments.get_deployment!(ctx.deployment.id)

    if Stalwart.server!(deployment.id).certificate_name == deployment.domain,
      do: {:skip, "it has the certificate for #{deployment.domain}"},
      else: :run
  end

  @impl true
  def run(_step, ctx) do
    deployment = Deployments.get_deployment!(ctx.deployment.id)
    timeout = Application.get_env(:homelab, :mail_certificate_timeout_ms, @timeout_ms)

    case Stalwart.Certificate.install(Stalwart.server!(deployment.id), deployment, timeout) do
      :ok -> {:ok, %{"deployment_id" => deployment.id, "host" => deployment.domain}}
      {:error, reason} -> {:error, Stalwart.describe(reason)}
    end
  end
end
