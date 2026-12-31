defmodule Homelab.Services.MailUpkeep do
  @moduledoc """
  What the mail server needs of HIAB while it runs.

  When HIAB starts, the helper containers it left when it last stopped are removed, see
  `Homelab.Stalwart.Helpers`. Once a day the mail server is given the certificate Traefik
  renewed for it, see `Homelab.Stalwart.Certificate.refresh/0`.
  """

  use GenServer

  require Logger

  alias Homelab.Stalwart.{Certificate, Helpers}

  @certificate_interval :timer.hours(24)
  @retry_interval :timer.minutes(1)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    # Traefik is up and answering a minute after HIAB started.
    Process.send_after(self(), :refresh, Keyword.get(opts, :first_after, :timer.minutes(1)))
    {:ok, %{}, {:continue, :remove_helpers}}
  end

  @impl true
  def handle_continue(:remove_helpers, state), do: {:noreply, remove_helpers(state)}

  @impl true
  def handle_info(:remove_helpers, state), do: {:noreply, remove_helpers(state)}

  def handle_info(:refresh, state) do
    _recorded = Certificate.refresh()
    Process.send_after(self(), :refresh, @certificate_interval)
    {:noreply, state}
  end

  defp remove_helpers(state) do
    with {:error, reason} <- Helpers.remove_all() do
      Logger.error("Mail helpers of an earlier run are not removed yet: #{inspect(reason)}")
      Process.send_after(self(), :remove_helpers, @retry_interval)
    end

    state
  end
end
