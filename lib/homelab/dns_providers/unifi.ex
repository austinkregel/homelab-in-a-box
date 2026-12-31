defmodule Homelab.DnsProviders.Unifi do
  @moduledoc """
  UniFi Network DNS provider for managing internal/LAN DNS records.

  UniFi has two DNS APIs: `Unifi.IntegrationApi` from Network 10.1, and `Unifi.LegacyApi`
  before it. The operator picks one in Settings, or leaves the choice to the console's
  version. A console that does not say which version it runs is an error, never taken for an
  old one.

  UniFi stores records flat (no zone concept). We filter by domain suffix to simulate
  zone-based management.

  MX and SRV records are written through the integration API only: Ubiquiti does not say how
  the legacy one takes them.
  """

  @behaviour Homelab.Behaviours.DnsProvider

  alias Homelab.DnsProviders.Unifi.{IntegrationApi, LegacyApi}
  alias Homelab.Networking.DnsZone
  alias Homelab.Settings

  # The first version with DNS in the integration API. Older ones have the API without it.
  @integration_dns_since {10, 1}

  @impl true
  def driver_id, do: "unifi"

  @impl true
  def display_name, do: "UniFi Network"

  @impl true
  def description, do: "Manage internal DNS records on your UniFi gateway"

  @impl true
  def scope, do: :internal

  @impl true
  def supported_types, do: ~w(A AAAA CNAME TXT SRV MX)

  @impl true
  def list_records(%DnsZone{name: zone_name}) do
    with {:ok, api, config} <- api(),
         {:ok, records} <- api.list(config) do
      {:ok, Enum.filter(records, &in_zone?(&1.name, zone_name))}
    end
  end

  @impl true
  def create_record(%DnsZone{} = zone, record) do
    with {:ok, api, config} <- api(), do: api.create(config, with_fqdn(record, zone))
  end

  @impl true
  def update_record(%DnsZone{} = zone, record_id, record) do
    with {:ok, api, config} <- api(), do: api.update(config, record_id, with_fqdn(record, zone))
  end

  @impl true
  def delete_record(%DnsZone{}, record_id) do
    with {:ok, api, config} <- api(), do: api.delete(config, record_id)
  end

  # --- Which API ---

  defp api do
    with {:ok, config} <- config(),
         {:ok, api} <- pick(config.api_version, config),
         do: {:ok, api, config}
  end

  defp pick("new", _config), do: {:ok, IntegrationApi}
  defp pick("legacy", _config), do: {:ok, LegacyApi}

  defp pick("auto", config) do
    with {:ok, version} <- IntegrationApi.version(config),
         {:ok, parsed} <- parse(version) do
      {:ok, if(parsed >= @integration_dns_since, do: IntegrationApi, else: LegacyApi)}
    else
      {:error, {:api_error, 404, _body}} -> {:ok, LegacyApi}
      {:error, reason} -> {:error, {:unifi_version_unknown, reason}}
    end
  end

  defp parse(version) do
    with [major, minor | _patch] <- String.split(version, "."),
         {major, ""} <- Integer.parse(major),
         {minor, ""} <- Integer.parse(minor) do
      {:ok, {major, minor}}
    else
      _ -> {:error, {:unexpected_answer, version}}
    end
  end

  # --- Names ---

  defp in_zone?(name, zone_name),
    do: String.ends_with?(name, ".#{zone_name}") or name == zone_name

  defp with_fqdn(record, zone), do: %{record | name: fqdn(record.name, zone.name)}

  defp fqdn("@", zone_name), do: zone_name

  defp fqdn(name, zone_name),
    do: if(in_zone?(name, zone_name), do: name, else: "#{name}.#{zone_name}")

  # --- Settings ---

  defp config do
    case {Settings.get("unifi_host"), Settings.get("unifi_api_key")} do
      {host, api_key} when is_nil(host) or is_nil(api_key) ->
        {:error, :not_configured}

      {host, api_key} ->
        {:ok,
         %{
           host: String.trim_trailing(host, "/"),
           api_key: api_key,
           site: Settings.get("unifi_site") || "default",
           api_version: Settings.get("unifi_api_version") || "auto",
           skip_tls_verify: Settings.get("unifi_skip_tls_verify") == "true"
         }}
    end
  end
end
