defmodule Homelab.Docker.HostRoutes do
  @moduledoc """
  The IPv4 routes of the machine Docker runs on.

  HIAB's container has a network namespace of its own and sees none of them. A helper
  container on the host's network does (`Homelab.Docker.HelperContainer`). Every table is
  read: a VPN client often puts its routes in one of its own.

  A route to everything is left out, and so are the two halves of one, `0.0.0.0/1` and
  `128.0.0.0/1`, which VPN clients add to go before the default route. Any more specific
  route, such as that of a Docker network, goes before all three.
  """

  alias Homelab.Docker.HelperContainer
  alias Homelab.Networking.Cidr

  @type route :: %{block: Cidr.block(), text: String.t()}

  # The words `ip route` puts before the destination of a route that is not a plain one.
  @kinds ~w(unicast local broadcast multicast anycast unreachable blackhole prohibit throw nat)

  # Half of all addresses. No route this wide says where one network is.
  @widest 1

  @doc "Every route, as `ip route` prints it (`text`) and the block it is for."
  @spec read() :: {:ok, [route()]} | {:error, term()}
  def read do
    with {:ok, helper} <- HelperContainer.create([], "host-routes", "host") do
      result = HelperContainer.run(helper, "ip -4 route show table all")
      removed = HelperContainer.remove(helper)
      with {:ok, output} <- result, :ok <- removed, do: parse(output)
    end
  end

  @doc """
  The routes in the output of `ip route`. `{:error, {:unreadable_route, line}}` for a line
  that names no destination: what it is for could be in the way of a network too.
  """
  @spec parse(String.t()) :: {:ok, [route()]} | {:error, {:unreadable_route, String.t()}}
  def parse(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, routes} ->
      case destination(String.split(line)) do
        {:ok, {_address, length}} when length <= @widest -> {:cont, {:ok, routes}}
        {:ok, block} -> {:cont, {:ok, [%{block: block, text: line} | routes]}}
        :error -> {:halt, {:error, {:unreadable_route, line}}}
      end
    end)
    |> case do
      {:ok, routes} -> {:ok, Enum.reverse(routes)}
      error -> error
    end
  end

  defp destination([kind, destination | _]) when kind in @kinds, do: destination([destination])
  defp destination(["default" | _]), do: {:ok, {0, 0}}

  defp destination([destination | _]),
    do: with({:ok, block} <- Cidr.parse(destination), do: {:ok, Cidr.normalize(block)})
end
