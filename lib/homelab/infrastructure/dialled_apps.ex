defmodule Homelab.Infrastructure.DialledApps do
  @moduledoc """
  Keeps HIAB able to reach the apps its own settings name.

  An operator can point HIAB at an app it runs by the app's name on Docker
  (`SpecBuilder.service_name/2`): a Pi-hole or a UniFi controller for DNS records, an
  identity provider, an S3 server for backups. That name resolves on the networks the app
  is on, and an app is on its space's network and on a route network it shares with Traefik
  alone. So HIAB joins the network of the space of each app a setting names.

  It never leaves one by itself. What else uses the membership is not recorded: the
  observability stack's space is joined for the stack (`Homelab.Observability.Stacks`).
  """

  import Ecto.Query

  alias Homelab.Backups.TargetConfig
  alias Homelab.Deployments.{Deployment, SpecBuilder}
  alias Homelab.Repo
  alias Homelab.SelfContainer
  alias Homelab.Settings

  @dialled ["pihole_url", "unifi_host", "oidc_issuer"]

  @doc """
  Joins the networks HIAB needs. Every one is attempted; the failures come back as
  `{:error, {:apps_not_reachable, [{network, reason}]}}`. Outside a container HIAB is on no
  Docker network, and there is nothing to join.
  """
  @spec join_networks() :: :ok | {:error, {:apps_not_reachable, [{String.t(), term()}]}}
  def join_networks do
    networks = if SelfContainer.id(), do: networks(), else: []

    case for(
           network <- networks,
           {:error, why} <- [SelfContainer.join(network)],
           do: {network, why}
         ) do
      [] -> :ok
      failures -> {:error, {:apps_not_reachable, failures}}
    end
  end

  @doc "The space networks of the apps HIAB's settings name."
  @spec networks() :: [String.t()]
  def networks do
    case hosts() do
      [] -> []
      hosts -> networks_of(hosts)
    end
  end

  # An app that was never deployed answers to no name, and its space may have no network.
  defp networks_of(hosts) do
    deployed =
      Deployment
      |> where([d], not is_nil(d.external_id))
      |> preload([:tenant, :app_template])
      |> Repo.all()

    for deployment <- deployed,
        SpecBuilder.service_name(deployment.tenant, deployment.app_template) in hosts,
        uniq: true,
        do: SpecBuilder.tenant_network(deployment.tenant)
  end

  # Each setting holds a URL, or a host with or without a port.
  defp hosts do
    for key <- [TargetConfig.settings_keys().s3.endpoint | @dialled],
        host = host(Settings.get(key)),
        do: host
  end

  defp host(value) when value in [nil, ""], do: nil

  defp host(value) do
    value = String.trim(value)
    uri = URI.parse(if value =~ "://", do: value, else: "//" <> value)
    uri.host && String.downcase(uri.host)
  end
end
