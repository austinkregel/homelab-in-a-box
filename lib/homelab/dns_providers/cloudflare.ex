defmodule Homelab.DnsProviders.Cloudflare do
  @moduledoc """
  Cloudflare DNS provider for managing public DNS records.

  Uses the Cloudflare API v4 to create, update, delete, and list
  DNS records within zones. A zone is addressed by the Cloudflare zone ID stored in
  `dns_zones.provider_zone_id`, or by its name when none is stored.

  MX and SRV are not among `supported_types/0`: Cloudflare takes an MX record's priority and
  an SRV record's fields in a form this driver does not write.
  """

  @behaviour Homelab.Behaviours.DnsProvider

  alias Homelab.DnsProviders.Request
  alias Homelab.Networking.DnsZone

  defp base_url do
    Application.get_env(:homelab, __MODULE__, [])[:base_url] ||
      "https://api.cloudflare.com/client/v4"
  end

  @impl true
  def driver_id, do: "cloudflare"

  @impl true
  def display_name, do: "Cloudflare DNS"

  @impl true
  def description, do: "Manage public DNS records via Cloudflare API"

  @impl true
  def scope, do: :public

  @impl true
  def supported_types, do: ~w(A AAAA CNAME TXT NS)

  @impl true
  def list_records(%DnsZone{} = zone) do
    with {:ok, token} <- require_token() do
      fetch_all_records(token, zone_ref(zone), 1, [])
    end
  end

  @impl true
  def create_record(%DnsZone{} = zone, record) do
    with {:ok, token} <- require_token() do
      body = %{
        type: record[:type] || record["type"],
        name: record[:name] || record["name"],
        content: record[:value] || record["value"],
        ttl: record[:ttl] || record["ttl"] || 300,
        proxied: false
      }

      case request(:post, "#{base_url()}/zones/#{zone_ref(zone)}/dns_records", token, json: body) do
        {:ok, %Req.Response{status: 200, body: %{"result" => result}}} ->
          {:ok, normalize_record(result)}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:api_error, status, body}}

        {:error, reason} ->
          {:error, {:connection_error, reason}}
      end
    end
  end

  @impl true
  def update_record(%DnsZone{} = zone, record_id, record) do
    with {:ok, token} <- require_token() do
      body = %{
        type: record[:type] || record["type"],
        name: record[:name] || record["name"],
        content: record[:value] || record["value"],
        ttl: record[:ttl] || record["ttl"] || 300,
        proxied: false
      }

      case request(:put, "#{base_url()}/zones/#{zone_ref(zone)}/dns_records/#{record_id}", token,
             json: body
           ) do
        {:ok, %Req.Response{status: 200, body: %{"result" => result}}} ->
          {:ok, normalize_record(result)}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:api_error, status, body}}

        {:error, reason} ->
          {:error, {:connection_error, reason}}
      end
    end
  end

  @impl true
  def delete_record(%DnsZone{} = zone, record_id) do
    with {:ok, token} <- require_token() do
      case request(
             :delete,
             "#{base_url()}/zones/#{zone_ref(zone)}/dns_records/#{record_id}",
             token
           ) do
        {:ok, %Req.Response{status: 200}} ->
          :ok

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:api_error, status, body}}

        {:error, reason} ->
          {:error, {:connection_error, reason}}
      end
    end
  end

  defp zone_ref(zone), do: zone.provider_zone_id || zone.name

  defp fetch_all_records(token, zone_id, page, acc) do
    case request(:get, "#{base_url()}/zones/#{zone_id}/dns_records", token,
           params: [page: page, per_page: 100]
         ) do
      {:ok, %Req.Response{status: 200, body: %{"result" => records, "result_info" => info}}} ->
        mapped = Enum.map(records, &normalize_record/1)
        all = acc ++ mapped
        total_pages = info["total_pages"] || 1

        if page < total_pages do
          fetch_all_records(token, zone_id, page + 1, all)
        else
          {:ok, all}
        end

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:api_error, status, body}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  defp normalize_record(r) do
    %{
      id: r["id"],
      name: r["name"],
      type: r["type"],
      value: r["content"],
      ttl: r["ttl"],
      proxied: r["proxied"]
    }
  end

  defp require_token do
    case Homelab.Settings.get("cloudflare_api_token") do
      nil -> {:error, :not_configured}
      token -> {:ok, token}
    end
  end

  defp request(method, url, token, opts \\ []) do
    [method: method, url: url, headers: [{"authorization", "Bearer #{token}"}]]
    |> Keyword.merge(Request.options())
    |> Keyword.merge(opts)
    |> Req.request()
  end
end
