defmodule Homelab.Infrastructure.DialledApps do
  @moduledoc """
  Keeps HIAB, and its Traefik, able to reach the apps HIAB's own settings name.

  An operator can point HIAB at an app it runs by the app's name on Docker
  (`SpecBuilder.service_name/2`): a Pi-hole or a UniFi controller for DNS records, an
  identity provider, an S3 server for backups, a collector for HIAB's own traces, metrics
  and logs. That name resolves on the networks the app is on, and an app is on its space's
  network and on a route network it shares with Traefik alone. So HIAB joins the network of
  the space of each app a setting names.

  Traefik asks one app itself: the one at the forward auth address, before every request to
  an app behind sign-in. That one often has no route, and so no network with Traefik on it.
  Traefik joins the network of its space, where the app's network aliases work too.

  HIAB never leaves one by itself. What else uses the membership is not recorded: the
  observability stack's space is joined for the stack (`Homelab.Observability.Stacks`).
  Traefik leaves with `Infrastructure.sync_traefik_tenant_networks/0`, once the forward auth
  address names no app of that space.
  """

  import Ecto.Query

  alias Homelab.Backups.TargetConfig
  alias Homelab.Config
  alias Homelab.Deployments.{Access, Deployment, SpecBuilder}
  alias Homelab.Infrastructure
  alias Homelab.Observability
  alias Homelab.Repo
  alias Homelab.SelfContainer
  alias Homelab.Settings

  @dialled ["pihole_url", "unifi_host", "oidc_issuer"]

  @type failure :: {String.t(), term()}

  @doc """
  Joins the networks HIAB and Traefik need. Every one is attempted; the failures come back
  as `{:error, {:apps_not_reachable, [{network, reason}]}}`. Outside a container HIAB is on
  no Docker network, and there is nothing for it to join.
  """
  @spec join_networks() :: :ok | {:error, {:apps_not_reachable, [failure()]}}
  def join_networks do
    hiab = if SelfContainer.id(), do: networks(), else: []

    joined =
      Enum.map(hiab, &{&1, SelfContainer.join(&1)}) ++
        Enum.map(traefik_networks(), &{&1, Infrastructure.connect_traefik_to_network(&1)})

    case for {network, {:error, why}} <- joined, do: {network, why} do
      [] -> :ok
      failures -> {:error, {:apps_not_reachable, failures}}
    end
  end

  @doc "The space networks of the apps HIAB's settings name."
  @spec networks() :: [String.t()]
  def networks, do: networks_of(hosts(), fn _deployment -> [] end)

  @doc "The space network of the app the forward auth address names, if it names one."
  @spec traefik_networks() :: [String.t()]
  def traefik_networks,
    do:
      networks_of(
        List.wrap(host(Config.forward_auth_address())),
        &Access.effective_network_aliases/1
      )

  # An app that was never deployed answers to no name, and its space may have no network.
  defp networks_of([], _aliases), do: []

  defp networks_of(hosts, aliases) do
    deployed =
      Deployment
      |> where([d], not is_nil(d.external_id))
      |> preload([:tenant, :app_template])
      |> Repo.all()

    for deployment <- deployed,
        name = SpecBuilder.service_name(deployment.tenant, deployment.app_template),
        Enum.any?([name | aliases.(deployment)], &(String.downcase(&1) in hosts)),
        uniq: true,
        do: SpecBuilder.tenant_network(deployment.tenant)
  end

  # Each setting holds a URL, or a host with or without a port. Where HIAB sends its own
  # signals is a setting in its environment, or that of the observability stack, which joins
  # and leaves its space's network itself.
  defp hosts do
    settings =
      for key <- [TargetConfig.settings_keys().s3.endpoint | @dialled], do: Settings.get(key)

    signals = Map.values(Observability.config_from_env())
    for value <- settings ++ signals, host = host(value), do: host
  end

  defp host(value) when value in [nil, ""], do: nil

  defp host(value) do
    value = String.trim(value)
    uri = URI.parse(if value =~ "://", do: value, else: "//" <> value)
    uri.host && String.downcase(uri.host)
  end
end
