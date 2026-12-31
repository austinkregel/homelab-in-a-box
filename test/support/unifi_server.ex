defmodule Homelab.TestFixtures.UnifiServer do
  @moduledoc """
  A UniFi console with both DNS APIs, on a Bypass instance.

  The integration API follows <https://developer.ui.com/network/v11.1.61/openapi.json>: the
  paths, the page envelope, the UUIDs, the fields of each policy type with their ranges, and
  the statuses of the answers that succeed. It refuses a body with a field missing or with one
  that its type does not have. The document lists no error statuses. A console running 11.1.65
  answered 400 to a field a type does not have and 404 to an id it does not know; the 401 here
  is an assumption.

  The legacy API is undocumented. Its bare array and row fields are those of a list captured
  from a real console, where only A, AAAA and CNAME rows have a `ttl`.

  Every request is sent to the process that called `start/2` as
  `{:unifi, method, path, body}`, with the path after `/proxy/network`.
  """

  @site_id "88f7af54-98f8-306a-a1c7-c9349722b1f6"
  @api_key "test-api-key"

  @name {:string, 1, 127}
  @port {:integer, 0, 65_535}
  @fields %{
    "A_RECORD" => %{
      "domain" => @name,
      "ipv4Address" => {:string, 1, 45},
      "ttlSeconds" => {:integer, 0, 86_400}
    },
    "AAAA_RECORD" => %{
      "domain" => @name,
      "ipv6Address" => {:string, 1, 45},
      "ttlSeconds" => {:integer, 0, 86_400}
    },
    "CNAME_RECORD" => %{
      "domain" => @name,
      "targetDomain" => @name,
      "ttlSeconds" => {:integer, 0, 604_800}
    },
    "MX_RECORD" => %{"domain" => @name, "mailServerDomain" => @name, "priority" => @port},
    "SRV_RECORD" => %{
      "domain" => @name,
      "service" => {:string, 1, 127},
      "protocol" => {:string, 1, 127},
      "serverDomain" => @name,
      "port" => @port,
      "priority" => @port,
      "weight" => @port
    },
    "TXT_RECORD" => %{"domain" => @name, "text" => {:string, 1, 1024}}
  }

  @doc "The id of the site whose short name is `default`."
  def site_id, do: @site_id

  @doc """
  Starts the console and stores the settings that point HIAB at it. Options: `:version`,
  `nil` for a console from before the integration API; `:policies` and `:static_dns`, what the
  two APIs hold at first.
  """
  def start(bypass, opts \\ []) do
    test = self()

    {:ok, state} =
      Agent.start_link(fn ->
        %{
          policies: Keyword.get(opts, :policies, []),
          static_dns: Keyword.get(opts, :static_dns, [])
        }
      end)

    version = Keyword.get(opts, :version, "11.1.61")

    Bypass.stub(bypass, :any, :any, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw != "", do: Jason.decode!(raw)
      conn = Plug.Conn.fetch_query_params(conn)
      ["proxy", "network" | path] = conn.path_info
      send(test, {:unifi, conn.method, Enum.join(path, "/"), body})

      {status, answer} =
        if Plug.Conn.get_req_header(conn, "x-api-key") == [@api_key],
          do: answer(conn.method, path, conn.query_params, body, state, version),
          else: {401, %{"message" => "Unauthorized"}}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(status, if(answer, do: Jason.encode!(answer), else: ""))
    end)

    Homelab.Settings.init_cache()
    Homelab.Settings.set("unifi_host", "http://localhost:#{bypass.port}")
    Homelab.Settings.set("unifi_api_key", @api_key)
    state
  end

  @doc "A policy as the console lists it."
  def policy(id, type, fields) do
    Map.merge(fields, %{
      "id" => id,
      "type" => type,
      "enabled" => true,
      "metadata" => %{"origin" => "USER_DEFINED"}
    })
  end

  # --- Integration API ---

  defp answer(_method, ["integration" | _], _query, _body, _state, nil), do: not_found()

  defp answer("GET", ["integration", "v1", "info"], _query, _body, _state, version),
    do: {200, %{"applicationVersion" => version}}

  defp answer("GET", ["integration", "v1", "sites"], query, _body, _state, _version) do
    page(
      [%{"id" => @site_id, "internalReference" => "default", "name" => "Default"}],
      query
    )
  end

  defp answer(
         method,
         ["integration", "v1", "sites", @site_id, "dns", "policies" | id],
         query,
         body,
         state,
         _version
       ),
       do: policies(method, id, query, body, state)

  # --- Legacy API ---

  defp answer(
         method,
         ["v2", "api", "site", "default", "static-dns" | id],
         _query,
         body,
         state,
         _version
       ),
       do: static_dns(method, id, body, state)

  defp answer(_method, _path, _query, _body, _state, _version), do: not_found()

  defp policies("GET", [], query, _body, state), do: page(held(state, :policies), query)

  defp policies("POST", [], _query, body, state) do
    with :ok <- valid(body) do
      {201, put(state, :policies, policy(Ecto.UUID.generate(), body["type"], body))}
    end
  end

  defp policies(method, [id], _query, body, state) do
    case {method, Enum.find(held(state, :policies), &(&1["id"] == id))} do
      {_method, nil} ->
        not_found()

      {"PUT", _there} ->
        with :ok <- valid(body) do
          drop(state, :policies, "id", id)
          {200, put(state, :policies, policy(id, body["type"], body))}
        end

      {"DELETE", _there} ->
        drop(state, :policies, "id", id)
        {200, nil}
    end
  end

  defp static_dns("GET", [], _body, state), do: {200, held(state, :static_dns)}

  defp static_dns("POST", [], body, state) do
    id = Ecto.UUID.generate()
    {200, put(state, :static_dns, Map.merge(%{"_id" => id, "enabled" => true}, body))}
  end

  defp static_dns("DELETE", [id], _body, state) do
    if Enum.any?(held(state, :static_dns), &(&1["_id"] == id)) do
      drop(state, :static_dns, "_id", id)
      {200, %{}}
    else
      not_found()
    end
  end

  defp static_dns(_method, _id, _body, _state), do: {405, nil}

  # --- What the APIs share ---

  defp held(state, api), do: Agent.get(state, & &1[api])

  defp put(state, api, entry) do
    Agent.update(state, &Map.update!(&1, api, fn entries -> entries ++ [entry] end))
    entry
  end

  defp drop(state, api, key, id) do
    Agent.update(state, fn held ->
      Map.update!(held, api, fn entries -> Enum.reject(entries, &(&1[key] == id)) end)
    end)
  end

  defp page(entries, query) do
    offset = String.to_integer(query["offset"] || "0")
    limit = String.to_integer(query["limit"] || "25")

    if limit > 200 do
      {400, %{"message" => "limit must be at most 200"}}
    else
      data = Enum.slice(entries, offset, limit)

      {200,
       %{
         "offset" => offset,
         "limit" => limit,
         "count" => length(data),
         "totalCount" => length(entries),
         "data" => data
       }}
    end
  end

  defp valid(%{"type" => type, "enabled" => enabled} = body)
       when is_map_key(@fields, type) and is_boolean(enabled) do
    fields = @fields[type]
    given = Map.drop(body, ["type", "enabled"])
    keys = Enum.uniq(Map.keys(fields) ++ Map.keys(given))

    case Enum.reject(keys, &fits?(given[&1], fields[&1])) do
      [] -> :ok
      wrong -> {400, %{"message" => "#{type}: invalid #{Enum.join(wrong, ", ")}"}}
    end
  end

  defp valid(_body), do: {400, %{"message" => "type and enabled are required"}}

  defp fits?(value, {:string, min, max}) when is_binary(value),
    do: String.length(value) in min..max

  defp fits?(value, {:integer, min, max}) when is_integer(value), do: value in min..max
  defp fits?(_value, _field), do: false

  defp not_found, do: {404, %{"message" => "Not found"}}
end
