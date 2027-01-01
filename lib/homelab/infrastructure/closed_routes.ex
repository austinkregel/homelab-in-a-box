defmodule Homelab.Infrastructure.ClosedRoutes do
  @moduledoc """
  The Traefik configuration that answers 503 for the routes of apps that lack their check,
  and for no others (`Homelab.Infrastructure.close_routes/2`).

  Each closed route gets a router of HIAB's with the same rule. Traefik sends a request to
  the router with the highest priority of those that match, and without a priority of its own
  a router has the length of its rule in bytes. So a priority one above the app's is enough,
  and it leaves alone what another app has at a longer path of the same host.

  That holds except where another app's router is exactly one higher, such as `/ab` beside a
  closed `/a`: the two would be equal, and either could get the request. Such a router is
  repeated here, one higher again, with the service and middlewares it has. When its
  container is down Traefik has no such service and leaves the repeated router out too.
  Writing "but not `/ab`" into the closed rule instead would open that path whenever the
  other app is down.

  The answer has the header by which HIAB knows its own pages (`x-hiab-hold`), so that it
  does not take it for the app's.
  """

  alias Homelab.Deployments.SpecBuilder

  @name "hiab-closed"
  @kept "hiab-kept"

  @typedoc "An HTTP router of another app, with the Traefik provider that has it."
  @type other :: {provider :: String.t(), SpecBuilder.router()}

  @doc "What the name of each closed router has in it."
  @spec name() :: String.t()
  def name, do: @name

  @doc """
  The content of the file for the `closed` routers, beside which Traefik has `others`.
  """
  @spec yaml([SpecBuilder.router()], [other()]) :: String.t()
  def yaml([], _others), do: "# No app is closed.\n"

  def yaml(closed, others) do
    closed =
      closed
      |> Enum.map(&%{rule: &1.rule, listen: listen(&1), priority: &1.priority + 1})
      |> Enum.uniq()
      |> Enum.sort()

    kept = kept(closed, others)

    Enum.join(
      ["http:", "  routers:"] ++
        named(closed, @name, &closed_router/1) ++
        named(kept, @kept, &kept_router/1) ++
        [
          "  middlewares:",
          "    #{@name}:",
          "      headers:",
          "        customResponseHeaders:",
          "          x-hiab-hold: \"closed\"",
          "  services:",
          "    #{@name}:",
          "      loadBalancer:",
          "        servers: []"
        ],
      "\n"
    ) <> "\n"
  end

  defp listen(router), do: Map.take(router, [:entry_points, :tls?])

  # From the lowest priority up: a repeated router can be equal to the next one.
  defp kept(closed, others) do
    rules = MapSet.new(closed, & &1.rule)

    {_taken, kept} =
      others
      |> Enum.reject(fn {_provider, router} -> router.rule in rules end)
      |> Enum.sort_by(fn {provider, router} -> {router.priority, router.rule, provider} end)
      |> Enum.reduce({closed, []}, fn {provider, router}, {taken, kept} ->
        if Enum.any?(taken, &(&1.priority == router.priority and both_match?(&1, router))) do
          raised = %{router | priority: router.priority + 1}
          {[raised | taken], [{provider, raised} | kept]}
        else
          {taken, kept}
        end
      end)

    Enum.reverse(kept)
  end

  # Whether one request can match both. Two rules that name other hosts cannot, and that is
  # all that is read of them.
  defp both_match?(one, other) do
    case {hosts(one.rule), hosts(other.rule)} do
      {:any, _hosts} -> true
      {_hosts, :any} -> true
      {ones, others} -> not MapSet.disjoint?(ones, others)
    end
  end

  # A host that a rule excludes says nothing about the ones it matches, and neither does a
  # pattern.
  defp hosts(rule) do
    found = for [_all, host] <- Regex.scan(~r/Host\(`([^`]+)`\)/, rule), do: String.downcase(host)
    if found == [] or rule =~ ~r/!|HostRegexp/, do: :any, else: MapSet.new(found)
  end

  defp named(routers, name, lines) do
    routers
    |> Enum.with_index()
    |> Enum.flat_map(fn {router, index} -> ["    #{name}-#{index}:" | lines.(router)] end)
  end

  defp closed_router(router) do
    [
      "      rule: #{string(router.rule)}",
      "      priority: #{router.priority}",
      "      service: #{@name}",
      "      middlewares: [\"#{@name}\"]"
    ] ++ listening(router.listen)
  end

  defp kept_router({provider, router}) do
    middlewares = Enum.map(router.middlewares, &at(&1, provider))

    [
      "      rule: #{string(router.rule)}",
      "      priority: #{router.priority}",
      "      service: #{string(at(router.service, provider))}"
    ] ++
      if(middlewares == [], do: [], else: ["      middlewares: #{string(middlewares)}"]) ++
      listening(router)
  end

  defp listening(router) do
    if(router.tls?, do: ["      tls: {}"], else: []) ++
      if(router.entry_points == [],
        do: [],
        else: ["      entryPoints: #{string(router.entry_points)}"]
      )
  end

  # A name without a provider is one of the provider that has the router.
  defp at(name, provider), do: if(name =~ "@", do: name, else: "#{name}@#{provider}")

  # JSON is YAML too, and its strings have the escapes of a double-quoted one.
  defp string(value), do: Jason.encode!(value)
end
