defmodule Homelab.Deployments.RouteProbe do
  @moduledoc """
  Whether Traefik reaches a deployment over its route network.

  Two questions for every route the deployment's container carries, its own and, for a
  netns donor, its children's:

    1. Does Traefik send the route's traffic to an address on the route network? Traefik's
       API says where it goes. A backend it still resolves on another network, or has not
       discovered yet, fails here.
    2. Does something answer? For a hostname, an HTTPS request to Traefik for that name:
       every answer counts except HIAB's own hold page and the 502 and 504 Traefik gives
       for a backend it cannot reach. For a TCP route, a TLS connection that stays open.

  The second question is not asked of a TCP route that only takes connections from some
  addresses, because HIAB is not at one of them. For an app behind SSO or LAN-only access
  the answer may be Traefik's own, a redirect or a refusal, and the first question is what
  covers the app.

  A child the operator stopped is left out: nothing listens where its route goes.
  """

  import Bitwise

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Netns, RouteNetwork, SpecBuilder}
  alias Homelab.Docker.Network
  alias Homelab.Repo

  @unreached [502, 504]

  @doc """
  `{:ok, hosts}` with the hosts whose routes were checked, or `{:error, message}` for the
  first route that does not work.
  """
  @spec check(Deployment.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def check(%Deployment{} = deployment) do
    deployment =
      deployment
      |> Deployments.with_associations()
      |> Repo.preload(network_children: [:app_template, :tenant])

    routes = routes(deployment)

    with {:ok, subnets} <- subnets(RouteNetwork.name(deployment)),
         :ok <- each(routes, &on_route_network(&1, subnets)),
         :ok <- each(routes, &answers/1) do
      {:ok, routes |> Enum.map(& &1.host) |> Enum.uniq()}
    end
  end

  defp routes(deployment) do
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

  defp subnets(network) do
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
        {:error, "Traefik could not be asked about #{route.host}: #{inspect(reason)}"}
    end
  end

  defp answers(%{protocol: :tcp, restricted?: true}), do: :ok

  defp answers(%{protocol: :tcp, host: host}) do
    case access().hold_open(host) do
      :ok -> :ok
      {:error, reason} -> {:error, "Traefik drops connections to #{host}: #{inspect(reason)}"}
    end
  end

  # A path under the host answers on the same name; one request per host is enough to show
  # that Traefik reaches the container.
  defp answers(%{protocol: :http, path: path}) when path not in [nil, "", "/"], do: :ok

  defp answers(%{protocol: :http, host: host}) do
    case access().reach(host) do
      {:ok, %{served_by: :app, status: status}} when status not in @unreached -> :ok
      {:ok, %{status: status}} -> {:error, "Traefik gets no answer from #{host} (#{status})."}
      {:error, reason} -> {:error, "Traefik does not answer for #{host}: #{inspect(reason)}"}
    end
  end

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
