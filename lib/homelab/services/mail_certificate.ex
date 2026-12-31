defmodule Homelab.Services.MailCertificate do
  @moduledoc """
  Once a day, gives the mail server the certificate Traefik renewed for it. See
  `Homelab.Stalwart.Certificate.refresh/0`.
  """

  use GenServer

  alias Homelab.Stalwart.Certificate

  @interval :timer.hours(24)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    # Traefik is up and answering a minute after HIAB started.
    Process.send_after(self(), :refresh, Keyword.get(opts, :first_after, :timer.minutes(1)))
    {:ok, %{interval: Keyword.get(opts, :interval, @interval)}}
  end

  @impl true
  def handle_info(:refresh, state) do
    _recorded = Certificate.refresh()
    Process.send_after(self(), :refresh, state.interval)
    {:noreply, state}
  end
end
