defmodule Homelab.DnsProviders.Pihole do
  @moduledoc """
  Pi-hole DNS provider for managing internal/LAN DNS records.

  Fallback for users without UniFi infrastructure. Manages local DNS
  entries via Pi-hole's API. Requires a running Pi-hole instance
  (typically provisioned via `Homelab.Infrastructure`).

  Pi-hole holds A and CNAME records only. It has no record ids, so a record's id here is its
  type and name.
  """

  @behaviour Homelab.Behaviours.DnsProvider

  alias Homelab.DnsProviders.Request
  alias Homelab.Networking.DnsZone

  @types ~w(A CNAME)

  @impl true
  def driver_id, do: "pihole"

  @impl true
  def display_name, do: "Pi-hole"

  @impl true
  def description, do: "Manage internal DNS records via Pi-hole"

  @impl true
  def scope, do: :internal

  @impl true
  def supported_types, do: @types

  @impl true
  def list_records(%DnsZone{name: zone_name}) do
    with {:ok, config} <- require_config(),
         {:ok, cnames} <- fetch(config, "cname"),
         {:ok, a_records} <- fetch(config, "a") do
      {:ok,
       normalize_a_records(a_records, zone_name) ++ normalize_cname_records(cnames, zone_name)}
    end
  end

  @impl true
  def create_record(%DnsZone{}, %{type: type}) when type not in @types,
    do: {:error, {:unsupported_record_type, type}}

  def create_record(%DnsZone{}, %{type: type, name: name, value: value}) do
    with {:ok, config} <- require_config() do
      {endpoint, body} = record_endpoint_and_body(type, name, value)

      case request(:post, "#{config.base_url}/api/dns/local/#{endpoint}", config, json: body) do
        {:ok, %Req.Response{status: status}} when status in [200, 201] ->
          {:ok, %{id: "#{type}:#{name}", name: name, type: type, value: value, ttl: 300}}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:api_error, status, body}}

        {:error, reason} ->
          {:error, {:connection_error, reason}}
      end
    end
  end

  @impl true
  def update_record(%DnsZone{}, _record_id, %{type: type}) when type not in @types,
    do: {:error, {:unsupported_record_type, type}}

  def update_record(%DnsZone{} = zone, record_id, record) do
    with :ok <- delete_record(zone, record_id) do
      create_record(zone, record)
    end
  end

  @impl true
  def delete_record(%DnsZone{}, record_id) do
    with {:ok, type, name} <- parse_id(record_id),
         {:ok, config} <- require_config() do
      {endpoint, _body} = record_endpoint_and_body(type, name, "")

      case request(
             :delete,
             "#{config.base_url}/api/dns/local/#{endpoint}/#{URI.encode(name)}",
             config
           ) do
        {:ok, %Req.Response{status: status}} when status in [200, 204] -> :ok
        {:ok, %Req.Response{status: 404}} -> :ok
        {:ok, %Req.Response{status: status, body: body}} -> {:error, {:api_error, status, body}}
        {:error, reason} -> {:error, {:connection_error, reason}}
      end
    end
  end

  # --- Helpers ---

  defp parse_id(record_id) do
    case String.split(record_id, ":", parts: 2) do
      [type, name] when type in @types -> {:ok, type, name}
      _ -> {:error, :unknown_record_id}
    end
  end

  defp fetch(config, kind) do
    case request(:get, "#{config.base_url}/api/dns/local/#{kind}", config) do
      {:ok, %Req.Response{status: 200, body: %{"data" => records}}} ->
        {:ok, records}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:api_error, status, body}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  defp normalize_a_records(records, zone_name) do
    records
    |> Enum.filter(&record_in_zone?(&1, zone_name))
    |> Enum.map(fn r ->
      %{
        id: "A:#{r["domain"] || r["name"]}",
        name: r["domain"] || r["name"],
        type: "A",
        value: r["ip"] || r["value"],
        ttl: 300
      }
    end)
  end

  defp normalize_cname_records(records, zone_name) do
    records
    |> Enum.filter(&record_in_zone?(&1, zone_name))
    |> Enum.map(fn r ->
      %{
        id: "CNAME:#{r["domain"] || r["name"]}",
        name: r["domain"] || r["name"],
        type: "CNAME",
        value: r["target"] || r["value"],
        ttl: 300
      }
    end)
  end

  defp record_in_zone?(record, zone_name) do
    domain = record["domain"] || record["name"] || record["key"] || ""
    String.ends_with?(domain, ".#{zone_name}") or domain == zone_name
  end

  defp record_endpoint_and_body("A", name, value) do
    {"a", %{"domain" => name, "ip" => value}}
  end

  defp record_endpoint_and_body("CNAME", name, value) do
    {"cname", %{"domain" => name, "target" => value}}
  end

  defp require_config do
    base_url = Homelab.Settings.get("pihole_url")
    api_key = Homelab.Settings.get("pihole_api_key")

    case {base_url, api_key} do
      {nil, _} -> {:error, :not_configured}
      {_, nil} -> {:error, :not_configured}
      _ -> {:ok, %{base_url: String.trim_trailing(base_url, "/"), api_key: api_key}}
    end
  end

  defp request(method, url, config, opts \\ []) do
    [method: method, url: url, headers: [{"x-api-key", config.api_key}]]
    |> Keyword.merge(Request.options())
    |> Keyword.merge(opts)
    |> Req.request()
  end
end
