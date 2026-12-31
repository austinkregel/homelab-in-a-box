defmodule Homelab.DnsProviders.Unifi.IntegrationApi do
  @moduledoc """
  The DNS policies of UniFi Network 10.1 and later, as documented at
  <https://developer.ui.com/network/v11.1.61/openapi.json>:
  `/proxy/network/integration/v1/sites/{siteId}/dns/policies`.

  - A site is addressed by a UUID. Its short name, the one older APIs use and HIAB's setting
    holds, is its `internalReference`.
  - Lists come in pages of at most 200.
  - Each record type has its own fields, and only A, AAAA and CNAME have a TTL. SRV gives the
    service and the protocol of its name in fields of their own, and `domain` is the rest.
  - An update replaces the whole policy.
  """

  alias Homelab.DnsProviders.Unifi.Client
  alias Homelab.Networking.DnsRecord

  @base "/proxy/network/integration/v1"
  @page 200
  @max_name 127
  @default_ttl 300

  # What a policy calls each record type and the field its value goes into, and the most
  # seconds its TTL can be.
  @types %{
    "A" => %{policy: "A_RECORD", value: "ipv4Address", max_ttl: 86_400},
    "AAAA" => %{policy: "AAAA_RECORD", value: "ipv6Address", max_ttl: 86_400},
    "CNAME" => %{policy: "CNAME_RECORD", value: "targetDomain", max_ttl: 604_800},
    "TXT" => %{policy: "TXT_RECORD", value: "text", max_ttl: nil},
    "SRV" => %{policy: "SRV_RECORD", value: "serverDomain", max_ttl: nil},
    "MX" => %{policy: "MX_RECORD", value: "mailServerDomain", max_ttl: nil}
  }
  @by_policy Map.new(@types, fn {type, %{policy: policy}} -> {policy, type} end)

  @doc "The UniFi Network version that answers, such as `11.1.61`."
  def version(config) do
    case Client.request(config, :get, "#{@base}/info", [200]) do
      {:ok, %{"applicationVersion" => version}} -> {:ok, version}
      {:ok, other} -> {:error, {:unexpected_answer, other}}
      error -> error
    end
  end

  def list(config) do
    with {:ok, path} <- policies_path(config),
         {:ok, policies} <- all_pages(config, path) do
      # HIAB writes no policy of another type, such as FORWARD_DOMAIN.
      {:ok, for(policy <- policies, @by_policy[policy["type"]], do: normalize(policy))}
    end
  end

  def create(config, record), do: write(config, :post, "", [200, 201], record)
  def update(config, id, record), do: write(config, :put, "/#{id}", [200], record)

  def delete(config, id) do
    with {:ok, path} <- policies_path(config),
         {:ok, _body} <- Client.request(config, :delete, "#{path}/#{id}", [200, 204]),
         do: :ok
  end

  defp write(config, method, id_path, expected, record) do
    with {:ok, body} <- policy(record),
         {:ok, path} <- policies_path(config),
         {:ok, %{"type" => _, "id" => _} = written} <-
           Client.request(config, method, path <> id_path, expected, json: body) do
      {:ok, normalize(written)}
    else
      {:ok, other} -> {:error, {:unexpected_answer, other}}
      error -> error
    end
  end

  # --- Sites ---

  defp policies_path(config) do
    with {:ok, sites} <- all_pages(config, "#{@base}/sites") do
      case Enum.find(sites, &(config.site in [&1["internalReference"], &1["id"]])) do
        %{"id" => id} ->
          {:ok, "#{@base}/sites/#{id}/dns/policies"}

        nil ->
          names = Enum.map(sites, & &1["internalReference"])
          {:error, {:unifi_site_not_found, config.site, names}}
      end
    end
  end

  # --- Pages ---

  defp all_pages(config, path, found \\ []) do
    params = [offset: length(found), limit: @page]

    case Client.request(config, :get, path, [200], params: params) do
      {:ok, %{"data" => data, "totalCount" => total}} when is_list(data) and is_integer(total) ->
        next_page(config, path, found ++ data, data, total)

      {:ok, other} ->
        {:error, {:unexpected_answer, other}}

      error ->
        error
    end
  end

  defp next_page(_config, _path, found, _data, total) when length(found) >= total,
    do: {:ok, found}

  # A list that stops short would make a record look gone.
  defp next_page(_config, _path, found, [], total),
    do: {:error, "gave #{length(found)} of the #{total} entries in a list"}

  defp next_page(config, path, found, _data, _total), do: all_pages(config, path, found)

  # --- Policies ---

  defp policy(%{type: type} = record) when is_map_key(@types, type) do
    owner = owner(record)

    with :ok <- short_enough(owner["domain"]),
         :ok <- short_enough(target(record)),
         {:ok, ttl} <- ttl(record, @types[type].max_ttl) do
      numbers = Map.new(DnsRecord.number_fields(type), &{to_string(&1), Map.fetch!(record, &1)})

      {:ok,
       %{
         "type" => @types[type].policy,
         "enabled" => true,
         @types[type].value => record.value
       }
       |> Map.merge(owner)
       |> Map.merge(numbers)
       |> Map.merge(ttl)}
    end
  end

  defp policy(%{type: type}), do: {:error, {:unsupported_record_type, type}}

  # The fields that together are the record's name.
  defp owner(%{type: "SRV", name: name}) do
    [service, protocol, domain] = String.split(name, ".", parts: 3)
    %{"service" => service, "protocol" => protocol, "domain" => domain}
  end

  defp owner(%{name: name}), do: %{"domain" => name}

  defp name(%{"type" => "SRV_RECORD"} = policy),
    do: "#{policy["service"]}.#{policy["protocol"]}.#{policy["domain"]}"

  defp name(policy), do: policy["domain"]

  # The name a record points at, for the types that point at one.
  defp target(%{type: type, value: value}) when type in ~w(CNAME MX SRV), do: value
  defp target(_record), do: ""

  defp short_enough(name) when byte_size(name) <= @max_name, do: :ok
  defp short_enough(name), do: {:error, "#{name} is longer than #{@max_name} characters"}

  defp ttl(_record, nil), do: {:ok, %{}}

  defp ttl(record, max) do
    case record[:ttl] || @default_ttl do
      ttl when ttl <= max ->
        {:ok, %{"ttlSeconds" => ttl}}

      ttl ->
        {:error, "the TTL of a #{record.type} record can be #{max} seconds at most, not #{ttl}"}
    end
  end

  defp normalize(%{"type" => policy_type} = policy) do
    type = @by_policy[policy_type]

    type
    |> DnsRecord.number_fields()
    |> Map.new(&{&1, policy[to_string(&1)]})
    |> Map.merge(%{
      id: policy["id"],
      name: name(policy),
      type: type,
      value: policy[@types[type].value],
      ttl: policy["ttlSeconds"]
    })
  end
end
