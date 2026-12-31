defmodule Homelab.Deployments.RouteProbe do
  @moduledoc """
  Whether Traefik reaches a deployment over its route network, as far as it did before the
  deployment was moved there.

  Two questions for the routes the deployment's container carries, its own and, for a
  netns donor, its children's:

    1. Does Traefik send the route's traffic to an address on the route network? Traefik's
       API says where it goes. A backend it still resolves on another network, or has not
       discovered yet, fails here.
    2. Does something answer? For a hostname, an HTTPS request to Traefik for that name:
       every answer counts except HIAB's own hold page, the 502 and 504 Traefik gives for a
       backend it cannot reach, and the 404 it gives for a route it does not serve. For a
       TCP route, a TLS connection that stays open.

  The second question is not asked of a TCP route that only takes connections from some
  addresses, because HIAB is not at one of them. For an app behind SSO or LAN-only access
  the answer may be Traefik's own, a redirect or a refusal, and the first question is what
  covers the app.

  A child the operator stopped is left out: nothing listens where its route goes.

  `ReleaseSteps.RecordRoutes` says what worked before the move. A route that got no answer
  then is not asked the second question. Of a container that was not up, Traefik may know
  nothing at all, because it leaves an unhealthy one out, so neither question is asked of it.
  """

  import Bitwise

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Netns, RouteNetwork, SpecBuilder}
  alias Homelab.Docker.Network
  alias Homelab.Repo

  @unreached [502, 504]

  @type route :: %{
          :protocol => :http | :tcp,
          :name => String.t(),
          :host => String.t(),
          optional(:path) => String.t() | nil,
          optional(:restricted?) => boolean()
        }

  @doc """
  `{:ok, hosts}` with the hosts whose routes were checked, or `{:error, message}` for the
  first route that does not work and has to. `before` is what `RecordRoutes` recorded.

  Only routes on the running container count. A setting saved during the move can add,
  change or remove one, and that takes effect with the next deploy.
  """
  @spec check(Deployment.t(), map()) :: {:ok, [String.t()]} | {:error, String.t()}
  def check(%Deployment{} = deployment, %{"up" => up, "routes" => recorded}),
    do: check_routes(deployment, if(deployment.id in up, do: recorded, else: :not_up))

  defp check_routes(_deployment, :not_up), do: {:ok, []}

  defp check_routes(deployment, recorded) do
    answered = for %{"answered" => true} = route <- recorded, do: load(route)
    known = Enum.uniq_by(Enum.map(recorded, &load/1) ++ routes(deployment), &key/1)

    with {:ok, labels} <- labels(deployment),
         carried = Enum.filter(known, &carried?(&1, labels)),
         {:ok, subnets} <- subnets(RouteNetwork.name(deployment), carried),
         :ok <- each(carried, &on_route_network(&1, subnets)),
         :ok <- each(Enum.filter(carried, &(&1 in answered)), &answers/1) do
      {:ok, carried |> Enum.map(& &1.host) |> Enum.uniq()}
    end
  end

  defp key(route), do: {route.protocol, route.name}

  defp labels(deployment) do
    case Homelab.Config.orchestrator().get_service(deployment.external_id) do
      {:ok, %{labels: labels}} -> {:ok, labels}
      {:error, reason} -> {:error, "The new container cannot be read: #{inspect(reason)}"}
    end
  end

  defp carried?(route, labels),
    do: Map.has_key?(labels, "traefik.#{route.protocol}.routers.#{route.name}.rule")

  @doc "A route as it is kept in a release step's handle, with whether it `answered`."
  @spec dump(route(), boolean()) :: map()
  def dump(route, answered) do
    %{
      "protocol" => to_string(route.protocol),
      "name" => route.name,
      "host" => route.host,
      "path" => route[:path],
      "restricted" => route[:restricted?] == true,
      "answered" => answered
    }
  end

  defp load(%{"protocol" => protocol} = route) do
    %{
      protocol: String.to_existing_atom(protocol),
      name: route["name"],
      host: route["host"],
      path: route["path"],
      restricted?: route["restricted"]
    }
  end

  @doc "Every route the deployment's container carries, its own and its netns children's."
  @spec routes(Deployment.t()) :: [route()]
  def routes(%Deployment{} = deployment) do
    deployment =
      deployment
      |> Deployments.with_associations()
      |> Repo.preload(network_children: [:app_template, :tenant])

    [deployment | Netns.children(deployment)]
    |> Enum.reject(&Deployment.operator_stopped?/1)
    |> Enum.flat_map(fn member ->
      http = for route <- SpecBuilder.route_names(member), do: Map.put(route, :protocol, :http)

      tcp =
        for route <- SpecBuilder.tcp_route_names(member), do: Map.put(route, :protocol, :tcp)

      http ++ tcp
    end)
  end

  defp each(routes, check) do
    Enum.reduce_while(routes, :ok, fn route, :ok ->
      case check.(route) do
        :ok -> {:cont, :ok}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  defp subnets(_network, []), do: {:ok, []}

  defp subnets(network, _routes) do
    case Network.subnets(network) do
      [] -> {:error, "Docker does not say which addresses the network #{network} has."}
      subnets -> {:ok, subnets}
    end
  end

  defp on_route_network(route, subnets) do
    case access().backends(route.protocol, route.name) do
      {:ok, []} ->
        {:error, "Traefik knows no container behind #{route.host} yet."}

      {:ok, addresses} ->
        if Enum.all?(addresses, &inside_any?(&1, subnets)),
          do: :ok,
          else:
            {:error,
             "Traefik sends #{route.host} to #{Enum.join(addresses, ", ")}, " <>
               "which is not on the app's route network (#{Enum.join(subnets, ", ")})."}

      {:error, :no_route} ->
        {:error, "Traefik has no route for #{route.host} yet."}

      {:error, reason} ->
        {:error, not_asked(route.host, reason)}
    end
  end

  @doc """
  Whether something answers at Traefik for `route`, wherever Traefik sends it. `:ok` too for
  a route that is not asked.
  """
  @spec answers(route()) :: :ok | {:error, String.t()}
  def answers(%{protocol: :tcp, restricted?: true}), do: :ok

  def answers(%{protocol: :tcp, host: host}) do
    case access().hold_open(host) do
      :ok -> :ok
      {:error, reason} -> {:error, "Traefik drops connections to #{host}: #{inspect(reason)}"}
    end
  end

  # A path under the host answers on the same name; one request per host is enough to show
  # that Traefik reaches the container.
  def answers(%{protocol: :http, path: path}) when path not in [nil, "", "/"], do: :ok

  def answers(%{protocol: :http, host: host} = route) do
    case access().reach(host) do
      {:ok, %{served_by: :app, status: 404}} -> app_not_found(route)
      other -> judge(other, host)
    end
  end

  # A 404 is the app's own, or Traefik's for a host it serves no route of. The two look
  # alike, so Traefik is asked whether it serves the route, and then for the app again: the
  # route may have come between the first answer and that.
  defp app_not_found(%{host: host} = route) do
    case access().router?(:http, route.name) do
      {:ok, true} -> host |> access().reach() |> judge(host)
      {:ok, false} -> {:error, "Traefik has no route for #{host} that works yet."}
      {:error, reason} -> {:error, not_asked(host, reason)}
    end
  end

  defp judge({:ok, %{served_by: :app, status: status}}, _host) when status not in @unreached,
    do: :ok

  defp judge({:ok, %{status: status}}, host),
    do: {:error, "Traefik gets no answer from #{host} (#{status})."}

  defp judge({:error, reason}, host),
    do: {:error, "Traefik does not answer for #{host}: #{inspect(reason)}"}

  defp not_asked(host, reason),
    do: "Traefik could not be asked about #{host}: #{inspect(reason)}"

  defp inside_any?(address, subnets), do: Enum.any?(subnets, &inside?(address, &1))

  # An address that is no IPv4 address, or a subnet that is no IPv4 one, is outside.
  defp inside?(address, cidr) do
    with [network, bits] <- String.split(cidr, "/"),
         {:ok, network} <- ipv4(network),
         {:ok, address} <- ipv4(address) do
      host_bits = 32 - String.to_integer(bits)
      network >>> host_bits == address >>> host_bits
    else
      _ -> false
    end
  end

  defp ipv4(text) do
    with {:ok, {a, b, c, d}} <- :inet.parse_ipv4strict_address(String.to_charlist(text)),
         do: {:ok, (a <<< 24) + (b <<< 16) + (c <<< 8) + d}
  end

  defp access,
    do: Application.get_env(:homelab, :traefik_access, Homelab.Infrastructure.TraefikAccess)
end
