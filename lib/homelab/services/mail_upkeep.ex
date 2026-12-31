defmodule Homelab.Services.MailUpkeep do
  @moduledoc """
  What the mail server needs of HIAB while it runs.

  When HIAB starts, the helper containers it left when it last stopped are removed, see
  `Homelab.Stalwart.Helpers`. Every minute it is looked up which addresses the mail server may
  not block, see `Homelab.Stalwart.Exemptions.follow/1`. Once a day it is given the certificate
  Traefik renewed for it, see `Homelab.Stalwart.Certificate.refresh/0`, and is told the
  exemptions even when they are the same, in case somebody deleted one.
  """

  use GenServer

  require Logger

  alias Homelab.Stalwart.{Certificate, Exemptions, Helpers}

  @certificate_interval :timer.hours(24)
  @exemptions_interval :timer.minutes(1)
  # Each try starts containers.
  @exemptions_retry_interval :timer.minutes(10)
  @retry_interval :timer.minutes(1)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    # Traefik is up and answering a minute after HIAB started.
    first = Keyword.get(opts, :first_after, :timer.minutes(1))
    Process.send_after(self(), :refresh, first)
    Process.send_after(self(), :follow_exemptions, first)
    {:ok, %{exempted: nil}, {:continue, :remove_helpers}}
  end

  @impl true
  def handle_continue(:remove_helpers, state), do: {:noreply, remove_helpers(state)}

  @impl true
  def handle_info(:remove_helpers, state), do: {:noreply, remove_helpers(state)}

  def handle_info(:refresh, state) do
    _recorded = Certificate.refresh()
    Process.send_after(self(), :refresh, @certificate_interval)
    {:noreply, %{state | exempted: nil}}
  end

  def handle_info(:follow_exemptions, state) do
    {exempted, wait} =
      case Exemptions.follow(state.exempted) do
        {:ok, exempted} -> {exempted, @exemptions_interval}
        {:error, _recorded} -> {nil, @exemptions_retry_interval}
      end

    Process.send_after(self(), :follow_exemptions, wait)
    {:noreply, %{state | exempted: exempted}}
  end

  defp remove_helpers(state) do
    with {:error, reason} <- Helpers.remove_all() do
      Logger.error("Mail helpers of an earlier run are not removed yet: #{inspect(reason)}")
      Process.send_after(self(), :remove_helpers, @retry_interval)
    end

    state
  end
end
