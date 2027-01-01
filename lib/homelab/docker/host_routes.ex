defmodule Homelab.Docker.HostRoutes do
  @moduledoc """
  The IPv4 routes of the machine Docker runs on.

  HIAB's container has a network namespace of its own and sees none of them. A helper
  container on the host's network does (`Homelab.Docker.HelperContainer`). Every table is
  read: a VPN client often puts its routes in one of its own.

  A route to everything is left out, and so are the two halves of one, `0.0.0.0/1` and
  `128.0.0.0/1`, which VPN clients add to go before the default route. Any more specific
  route, such as that of a Docker network, goes before all three.

  `read/0` starts a container each time. `Homelab.Docker.KnownRoutes` keeps what it read.
  """

  require Logger

  alias Homelab.Docker.HelperContainer
  alias Homelab.Networking.Cidr

  @type route :: %{block: Cidr.block(), text: String.t()}

  # The words `ip route` puts before the destination of a route that is not a plain one.
  @kinds ~w(unicast local broadcast multicast anycast unreachable blackhole prohibit throw nat)

  # Half of all addresses. No route this wide says where one network is.
  @widest 1

  @purpose "host-routes"

  # Listing routes takes a moment. This is for the image, 4 MB, the first time.
  @within_ms 30_000

  @doc """
  Every route, as `ip route` prints it (`text`) and the block it is for.

  `{:error, {:no_answer_within, ms}}` when that takes longer than half a minute. The helper
  is then removed, as is one that an earlier read left because HIAB was killed.
  """
  @spec read() :: {:ok, [route()]} | {:error, term()}
  def read do
    client = Process.get(:docker_client)

    task =
      Task.async(fn ->
        if client, do: Process.put(:docker_client, client)
        read_in_helper()
      end)

    case Task.yield(task, within_ms()) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      nil ->
        remove_left()
        {:error, {:no_answer_within, within_ms()}}
    end
  end

  # A helper that Docker cannot remove is stopped and does nothing, and the routes are needed
  # all the same: no network can be made without them.
  defp read_in_helper do
    remove_left()

    with {:ok, helper} <- HelperContainer.create([], HelperContainer.labels(@purpose), "host") do
      result = HelperContainer.run(helper, "ip -4 route show table all")
      helper |> HelperContainer.remove() |> log_not_removed()
      with {:ok, output} <- result, do: parse(output)
    end
  rescue
    error -> {:error, error}
  end

  @doc """
  Removes the helpers that reads of this HIAB left, for its start and before each read. The
  next read tries again one that cannot be removed now.
  """
  @spec remove_left() :: :ok
  def remove_left, do: @purpose |> HelperContainer.remove_left() |> log_not_removed()

  defp log_not_removed(:ok), do: :ok

  defp log_not_removed({:error, reason}),
    do: Logger.warning("[host_routes] a helper is not removed: #{inspect(reason)}")

  defp within_ms, do: Application.get_env(:homelab, :host_routes_within_ms, @within_ms)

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
