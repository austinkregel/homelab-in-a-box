defmodule Homelab.DnsProviders.Unifi.LegacyApi do
  @moduledoc """
  The DNS records of UniFi Network 8.x and later: `/proxy/network/v2/api/site/{site}/static-dns`,
  where the site is its short name.

  Ubiquiti does not document this API. The list is a bare array, and only A, AAAA and CNAME
  rows have a `ttl`.
  """

  alias Homelab.DnsProviders.Unifi.Client

  @types ~w(A AAAA CNAME TXT)

  def list(config) do
    case Client.request(config, :get, path(config), [200]) do
      {:ok, rows} when is_list(rows) -> {:ok, Enum.map(rows, &normalize/1)}
      {:ok, other} -> {:error, {:unexpected_answer, other}}
      error -> error
    end
  end

  def create(_config, %{type: type}) when type not in @types,
    do: {:error, {:unifi_legacy_type, type}}

  def create(config, record) do
    body = %{"record_type" => record.type, "key" => record.name, "value" => record.value}

    with {:ok, row} <- Client.request(config, :post, path(config), [200, 201], json: body),
         do: {:ok, normalize(row)}
  end

  # There is no update that is known to work, so the record is replaced.
  def update(_config, _id, %{type: type}) when type not in @types,
    do: {:error, {:unifi_legacy_type, type}}

  def update(config, id, record) do
    with :ok <- delete(config, id), do: create(config, record)
  end

  def delete(config, id) do
    with {:ok, _body} <- Client.request(config, :delete, path(config, id), [200, 204]), do: :ok
  end

  defp path(config), do: "/proxy/network/v2/api/site/#{config.site}/static-dns"
  defp path(config, id), do: "#{path(config)}/#{id}"

  defp normalize(row) do
    %{
      id: row["_id"],
      name: row["key"],
      type: row["record_type"],
      value: row["value"],
      ttl: row["ttl"]
    }
  end
end
