defmodule Homelab.Services.SystemStatusMonitor do
  @moduledoc """
  Runs `Homelab.SystemStatus.check/0` every 10 seconds, keeps the latest result where
  `Homelab.SystemStatus.current/0` reads it, and broadcasts each result on
  `Homelab.SystemStatus.topic/0`.

  One process checks for every open page, so the daemon is pinged once per interval
  rather than once per tab.
  """

  use GenServer

  alias Homelab.SystemStatus

  @interval :timer.seconds(10)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Runs the checks now and returns the result, which is also stored and broadcast."
  @spec check_now() :: SystemStatus.t()
  def check_now, do: GenServer.call(__MODULE__, :check_now, :timer.seconds(30))

  @impl true
  def init(opts) do
    :ets.new(SystemStatus.table(), [:named_table, :protected, read_concurrency: true])
    {:ok, %{interval: Keyword.get(opts, :interval, @interval)}, {:continue, :check}}
  end

  @impl true
  def handle_continue(:check, state) do
    publish()
    {:noreply, schedule(state)}
  end

  @impl true
  def handle_info(:check, state) do
    publish()
    {:noreply, schedule(state)}
  end

  @impl true
  def handle_call(:check_now, _from, state), do: {:reply, publish(), state}

  defp publish do
    status = SystemStatus.check()
    :ets.insert(SystemStatus.table(), {:status, status})
    Phoenix.PubSub.broadcast(Homelab.PubSub, SystemStatus.topic(), {:system_status, status})
    status
  end

  defp schedule(%{interval: :manual} = state), do: state

  defp schedule(%{interval: interval} = state) do
    Process.send_after(self(), :check, interval)
    state
  end
end
