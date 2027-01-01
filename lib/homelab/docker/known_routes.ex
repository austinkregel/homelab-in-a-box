defmodule Homelab.Docker.KnownRoutes do
  @moduledoc """
  What was last read of the host's routes (`Homelab.Docker.HostRoutes`), and when to read
  them again.

  A read takes a container of its own, and when Docker is slow or has to pull the image, up
  to half a minute. So they are kept for five minutes, one read goes on at a time, and there
  are two ways to ask:

    * `:wait`, for a deploy: reads them now when none are kept
    * `:known`, for what has to go on with other work, such as the reconciler, which closes
      the routes of apps that lack their check: takes what is there, and has them read in
      the background when that is nothing. After a read that failed it is a minute before
      the next one.
  """

  alias Homelab.Docker.HostRoutes

  @kept_for_ms 5 * 60 * 1000
  @again_after_ms 60 * 1000

  @type reading :: :wait | :known
  @type answer :: {:ok, [HostRoutes.route()]} | {:error, term()}

  @doc """
  The routes. With `:known`, `{:error, :not_read_yet}` while the first read goes on, and the
  reason of the last read when that failed.
  """
  @spec get(reading()) :: answer()
  def get(reading) do
    case last() do
      {_began, ended, {:ok, routes}} ->
        if age_ms(ended) < kept_for_ms(), do: {:ok, routes}, else: missing(reading)

      _failed_or_none ->
        missing(reading)
    end
  end

  defp missing(:wait), do: read_since(now())

  defp missing(:known) do
    asked = now()
    ask()

    case last() do
      {_began, _ended, {:error, reason}} -> {:error, reason}
      {began, _ended, {:ok, routes}} when began >= asked -> {:ok, routes}
      _older_or_none -> {:error, :not_read_yet}
    end
  end

  @doc "The moment to give `read_since/1`."
  @spec now() :: integer()
  def now, do: System.monotonic_time()

  @doc "What a read that began at `moment` or later found, which is a new one unless there was one."
  @spec read_since(integer()) :: answer()
  def read_since(moment) do
    alone(:infinity, fn ->
      case last() do
        {began, _ended, answer} when began >= moment -> answer
        _older_or_none -> read()
      end
    end)
  end

  @doc """
  Has the routes read again in the background, unless a read goes on or the last one ended
  less than a minute ago.
  """
  @spec ask() :: :ok
  def ask do
    if due?() do
      client = Process.get(:docker_client)

      start(fn -> read_if_due(client) end)
    end

    :ok
  end

  defp read_if_due(client) do
    if client, do: Process.put(:docker_client, client)
    alone(0, fn -> if due?(), do: read() end)
  end

  defp due? do
    case last() do
      nil -> true
      {_began, ended, _answer} -> age_ms(ended) >= again_after_ms()
    end
  end

  defp read do
    began = now()
    answer = reader().read()
    :persistent_term.put(__MODULE__, {began, now(), answer})
    answer
  end

  @doc "Has the routes read again the next time they are needed."
  @spec forget() :: :ok
  def forget do
    :persistent_term.erase(__MODULE__)
    :ok
  end

  defp last, do: :persistent_term.get(__MODULE__, nil)

  # With no retries, nothing is done while another read goes on.
  defp alone(retries, fun), do: :global.trans({__MODULE__, self()}, fun, [node()], retries)

  defp age_ms(moment), do: System.convert_time_unit(now() - moment, :native, :millisecond)

  defp start(fun) do
    case Application.get_env(:homelab, :host_routes_in, :background) do
      :background -> {:ok, _pid} = Task.start(fun)
      :caller -> fun.()
    end
  end

  defp kept_for_ms, do: Application.get_env(:homelab, :host_routes_ms, @kept_for_ms)

  defp again_after_ms,
    do: Application.get_env(:homelab, :host_routes_again_ms, @again_after_ms)

  defp reader, do: Application.get_env(:homelab, :host_routes, HostRoutes)
end
