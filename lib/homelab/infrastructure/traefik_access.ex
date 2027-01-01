defmodule Homelab.Infrastructure.TraefikAccess do
  @moduledoc """
  Asks the running Traefik what it does with a route, at its address on HIAB's own network
  rather than at the public one: DNS, a router's NAT and a certificate being issued say
  nothing about whether Traefik reaches the app.

  Every function takes `:port` for a Traefik that listens elsewhere than HIAB's does, and
  those that ask the API take `:get`, a function of a path that asks it another way.
  """

  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.ClosedRoutes
  alias Homelab.Networking.UrlProbe

  @timeout 5_000

  # How long a TCP route's connection has to stay open to show that Traefik reached the
  # backend. A backend it cannot dial closes the connection as soon as the dial fails.
  @held_open_ms 1_000

  @doc "Whether Traefik runs and its API answers, which is what the rest of this module asks."
  @spec ready(keyword()) :: :ok | {:error, term()}
  def ready(opts \\ []) do
    case api("/api/version", opts) do
      {:ok, _version} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The addresses Traefik sends the traffic of the route named `name` to, from its API.
  `protocol` is `:http` or `:tcp`; `name` is one of `SpecBuilder.route_names/1` or
  `SpecBuilder.tcp_route_names/1`. `{:error, :no_route}` when Traefik has no such service.
  """
  @spec backends(:http | :tcp, String.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def backends(protocol, name, opts \\ []) do
    case api("/api/#{protocol}/services/#{name}@#{SpecBuilder.traefik_provider()}", opts) do
      {:ok, body} -> {:ok, servers(body)}
      {:error, {:traefik_api, 404}} -> {:error, :no_route}
      {:error, reason} -> {:error, reason}
    end
  end

  # The entry point `reach/2` asks.
  @https "websecure"

  @doc """
  Whether Traefik serves the HTTP route named `name` over HTTPS. It keeps a router it cannot
  serve, because the router names a middleware or a service it does not have, and marks it
  disabled. For such a router, and for one it does not have, Traefik answers 404 itself.

  An entry point with a middleware of its own gets its own copy of each router that names
  it, `websecure-<name>`, and `<name>` is left with the other entry points. HIAB's Traefik
  has such a middleware, and when that is missing only the copy is disabled. So the copy is
  what is asked about, and `<name>` when there is none.
  """
  @spec router?(String.t(), keyword()) :: {:ok, boolean()} | {:error, term()}
  def router?(name, opts \\ []) do
    router =
      with {:error, {:traefik_api, 404}} <- router("#{@https}-#{name}", opts),
           do: router(name, opts)

    case router do
      {:ok, body} ->
        {:ok, body["status"] != "disabled" and @https in List.wrap(body["entryPoints"])}

      {:error, {:traefik_api, 404}} ->
        {:ok, false}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp router(name, opts),
    do: api("/api/http/routers/#{name}@#{SpecBuilder.traefik_provider()}", opts)

  @doc """
  The rules of the routes Traefik has closed by now (`Homelab.Infrastructure.close_routes/2`).
  It reads that file again when it changes, at most once every two seconds.
  """
  @spec closed_rules(keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def closed_rules(opts \\ []) do
    query = URI.encode_query(search: ClosedRoutes.name(), per_page: 10_000)

    with {:ok, routers} <- api("/api/http/routers?#{query}", opts),
         do: {:ok, for(%{"rule" => rule, "provider" => "file"} <- routers, do: rule)}
  end

  @doc """
  Whether Traefik runs as HIAB would start it now. `{:error, :due_for_replacement}` when the
  next release of an app with a route, or `GatewayProvisioner`, will replace it.
  """
  @spec up_to_date() :: :ok | {:error, term()}
  def up_to_date, do: Infrastructure.traefik_up_to_date()

  defp api(path, opts), do: Keyword.get(opts, :get, &get(&1, opts)).(path)

  defp get(path, opts) do
    with {:ok, address} <- Infrastructure.traefik_address() do
      url = "http://#{address}:#{Keyword.get(opts, :port, 8080)}#{path}"

      case Req.get(url, retry: false, receive_timeout: @timeout) do
        {:ok, %Req.Response{status: 200, body: body}} -> {:ok, body}
        {:ok, %Req.Response{status: status}} -> {:error, {:traefik_api, status}}
        {:error, reason} -> {:error, {:traefik_api, reason}}
      end
    end
  end

  # The hosts of a service as the API describes it. An HTTP server is a `url`, a TCP one an
  # `address`.
  defp servers(body) do
    for server <- get_in(body, ["loadBalancer", "servers"]) || [] do
      case server do
        %{"url" => url} -> URI.parse(url).host
        %{"address" => address} -> address |> String.split(":") |> hd()
      end
    end
  end

  @doc "What answers `https://<host>/` at Traefik. See `UrlProbe.reach/2`."
  @spec reach(String.t(), keyword()) :: {:ok, UrlProbe.result()} | {:error, term()}
  def reach(host, opts \\ []) do
    with {:ok, address} <- Infrastructure.traefik_address() do
      via = "#{address}:#{Keyword.get(opts, :port, 443)}"
      UrlProbe.reach(host, via: via, timeout: @timeout)
    end
  end

  @doc """
  Whether a TLS connection for `host` stays open, which it does once Traefik has reached
  the backend of the TCP route. The backend is sent nothing: most datastores wait for the
  client to speak first, and one that speaks first answers.
  """
  @spec hold_open(String.t(), keyword()) :: :ok | {:error, term()}
  def hold_open(host, opts \\ []) do
    with {:ok, address} <- Infrastructure.traefik_address() do
      connect_opts = [
        verify: :verify_none,
        server_name_indication: String.to_charlist(host),
        # The one protocol the routers' TLS options name (`Infrastructure.postgres_tls_options/0`).
        alpn_advertised_protocols: ["postgresql"],
        active: false
      ]

      port = Keyword.get(opts, :port, 443)

      case :ssl.connect(String.to_charlist(address), port, connect_opts, @timeout) do
        {:ok, socket} ->
          held = :ssl.recv(socket, 0, @held_open_ms)
          :ssl.close(socket)
          held_open(held)

        {:error, reason} ->
          {:error, {:tls_handshake_failed, reason}}
      end
    end
  end

  defp held_open({:ok, _data}), do: :ok
  defp held_open({:error, :timeout}), do: :ok
  defp held_open({:error, reason}), do: {:error, {:connection_dropped, reason}}
end
