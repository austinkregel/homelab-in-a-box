defmodule Homelab.Behaviours.DnsProvider do
  @moduledoc """
  Behaviour for DNS record management.

  Implementations manage DNS records for providers like Cloudflare,
  UniFi Network, Pi-hole, etc. Providers may be scoped to public
  (external) or internal (LAN) DNS resolution.

  Every call that touches records gets the zone's row, and each driver takes from it what
  its API addresses a zone by: Cloudflare the id it gave the zone, UniFi and Pi-hole the
  zone's name.

  A record passed to a driver is a map of `:name` (relative to the zone, `"@"` for the zone
  itself), `:type`, `:value`, `:ttl`, `:priority`, `:weight` and `:port`; the last three are
  nil unless the type has them. A record a driver returns has an `:id` and those same keys,
  with its full name.
  """

  alias Homelab.Networking.DnsZone

  @callback driver_id() :: String.t()
  @callback display_name() :: String.t()
  @callback description() :: String.t()

  @doc "The scope this provider operates in: :public, :internal, or :both"
  @callback scope() :: :public | :internal | :both

  @doc "The record types this driver writes. Any other is refused before a request is made."
  @callback supported_types() :: [String.t()]

  @callback list_records(zone :: DnsZone.t()) :: {:ok, [map()]} | {:error, term()}

  @callback create_record(zone :: DnsZone.t(), record :: map()) ::
              {:ok, map()} | {:error, term()}

  @callback update_record(zone :: DnsZone.t(), record_id :: String.t(), record :: map()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  Deletes the record with this id. `{:error, :unknown_record_id}` when the id is not one this
  provider gives out, as after the operator changed providers.
  """
  @callback delete_record(zone :: DnsZone.t(), record_id :: String.t()) ::
              :ok | {:error, term()}
end
