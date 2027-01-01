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

  # Removing one that has ended takes less.
  @removed_within_ms 10_000

  @doc """
  Every route, as `ip route` prints it (`text`) and the block it is for.

  `{:error, {:no_answer_within, ms}}` when that takes longer than half a minute. The helper
  is removed afterwards, as is one that an earlier read left because HIAB was killed.

  One that Docker cannot remove is stopped and does nothing, and the routes are needed all
  the same: no network can be made without them. So whether it is removed does not change
  the answer, and the next read uses it again rather than leaving one more.
  """
  @spec read() :: {:ok, [route()]} | {:error, term()}
  def read do
    result = within(setting(:host_routes_within_ms, @within_ms), &read_in_helper/0)
    remove_left()
    result
  end

  defp read_in_helper do
    with {:ok, output} <- run_in_helper(), do: parse(output)
  rescue
    error -> {:error, error}
  end

  defp run_in_helper do
    with {:ok, helper} when helper != nil <- HelperContainer.idle(@purpose),
         {:ok, output} <- list_in(helper) do
      {:ok, output}
    else
      _none_or_it_does_not_run ->
        with {:ok, helper} <-
               HelperContainer.create([], HelperContainer.labels(@purpose), "host"),
             do: list_in(helper)
    end
  end

  defp list_in(helper), do: HelperContainer.run(helper, "ip -4 route show table all")

  @doc """
  Removes the helpers that reads of this HIAB left, for its start and after each read. It
  waits ten seconds at most. The next read tries again one that cannot be removed now.
  """
  @spec remove_left() :: :ok
  def remove_left do
    :host_routes_removed_within_ms
    |> setting(@removed_within_ms)
    |> within(fn -> HelperContainer.remove_left(@purpose) end)
    |> log_not_removed()
  end

  # What `fun` returns, in a process of its own that is stopped after `ms`.
  defp within(ms, fun) do
    client = Process.get(:docker_client)

    task =
      Task.async(fn ->
        if client, do: Process.put(:docker_client, client)
        fun.()
      end)

    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, {:no_answer_within, ms}}
    end
  end

  defp log_not_removed(:ok), do: :ok

  defp log_not_removed({:error, reason}),
    do: Logger.warning("[host_routes] a helper is not removed: #{inspect(reason)}")

  defp setting(key, default), do: Application.get_env(:homelab, key, default)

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
