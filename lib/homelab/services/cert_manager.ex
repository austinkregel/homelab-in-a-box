defmodule Homelab.Services.CertManager do
  @moduledoc """
  Records what certificate each domain is serving, from a TLS handshake.

  Traefik orders and renews certificates itself, for every router that names a resolver.
  Each pass observes every domain with `Homelab.Networking.TlsObserver`, which records
  what each one serves together with the `tls_status` and `tls_expires_at` decided from
  it, the same way the Domains page's re-check does. The pass counts the renewals those
  writes recorded, and puts each domain whose write failed on the Activity feed.

  It also owns the TLS-enforcement latch. A fresh box serves plain HTTP — Traefik is
  provisioned without the HTTP->HTTPS redirect, because redirecting to an entrypoint
  that is still presenting Traefik's built-in self-signed default makes the control
  plane unreachable rather than merely unencrypted, and a domain registered this
  morning can be a day away from resolving.

  So each pass asks the one question that settles it: does the base domain *actually*
  serve a real certificate right now? `Homelab.Networking.TlsProbe` answers with a
  handshake rather than with the gateway's opinion, which matters here — Traefik
  reports a router as active while serving the default cert. The first time the answer
  is yes, the latch is set and the next `ensure_traefik/0` adds the redirect.

  One way only. Nothing here clears the latch, so a certificate that later expires or
  fails to renew produces alarms, never a silent downgrade of an already-HTTPS box back
  to plain HTTP.
  """

  use GenServer
  require Logger

  alias Homelab.Networking.TlsObserver
  alias Homelab.Services.ActivityLog

  @default_interval :timer.hours(6)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def status do
    GenServer.call(__MODULE__, :status)
  end

  def check_now do
    GenServer.cast(__MODULE__, :check_now)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @default_interval)
    enabled = Keyword.get(opts, :enabled, true)

    if enabled do
      jitter = :rand.uniform(:timer.seconds(15))
      Process.send_after(self(), :check_certs, jitter)
    end

    {:ok, %{interval: interval, enabled: enabled, last_check_at: nil, renewed_count: 0}}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, state, state}
  end

  @impl true
  def handle_cast(:check_now, state) do
    send(self(), :check_certs)
    {:noreply, state}
  end

  @impl true
  def handle_info(:check_certs, state) do
    if Homelab.Config.gateway() do
      # Every domain's handshake, status and expiry are recorded here, which is what the
      # Domains page reads — it does not probe for itself.
      outcomes = TlsObserver.observe_all()
      renewed = Enum.count(outcomes, fn {_fqdn, outcome} -> outcome.renewed? end)
      report_write_failures(outcomes)

      maybe_enforce_tls()

      Process.send_after(self(), :check_certs, state.interval)

      {:noreply,
       %{
         state
         | last_check_at: DateTime.utc_now(),
           renewed_count: state.renewed_count + renewed
       }}
    else
      Process.send_after(self(), :check_certs, state.interval)
      {:noreply, %{state | last_check_at: DateTime.utc_now()}}
    end
  end

  # Nobody is watching a pass, so a domain whose check could not be saved goes on the
  # Activity feed: until a later check is saved, its row on the Domains page shows the
  # previous one.
  defp report_write_failures(outcomes) do
    for {fqdn, reason} <- TlsObserver.write_failures(outcomes) do
      ActivityLog.error(
        "tls",
        "Couldn't save the TLS check for #{fqdn} (#{reason}). " <>
          "The Domains page still shows its previous check.",
        %{fqdn: fqdn}
      )
    end

    :ok
  end

  # Flips the redirect on the first time the base domain serves a certificate a browser
  # would accept. Anything else — a handshake that fails, the self-signed default, a
  # cert for some other name, an expired one — leaves the box on plain HTTP, which is
  # reachable, rather than on a redirect to a cert the browser refuses.
  defp maybe_enforce_tls do
    base = Homelab.Config.base_domain()

    cond do
      Homelab.Infrastructure.tls_enforced?() ->
        :ok

      is_nil(base) or base == "" ->
        :ok

      true ->
        case tls_probe().inspect_domain(base) do
          # `:expiring` is a trusted cert that happens to be near renewal — a browser
          # accepts it, so it is every bit as good a reason to start enforcing as
          # `:valid`. Renewal is Traefik's job, not this latch's.
          {:ok, %{status: status}} when status in [:valid, :expiring] ->
            report_enforce_refusal(base, Homelab.Infrastructure.enforce_tls())

          {:ok, %{status: status}} ->
            Logger.debug(
              "CertManager: #{base} is serving a #{status} certificate; staying on plain HTTP"
            )

            :ok

          {:error, reason} ->
            Logger.debug(
              "CertManager: could not read #{base}'s certificate (#{inspect(reason)}); " <>
                "staying on plain HTTP"
            )

            :ok
        end
    end
  end

  # Nobody is watching a pass, so a latch that could not be recorded goes on the Activity
  # feed. The next pass tries again.
  defp report_enforce_refusal(_base, :ok), do: :ok

  defp report_enforce_refusal(base, {:error, changeset}) do
    ActivityLog.error(
      "tls",
      "#{base} serves a trusted certificate, but HTTPS enforcement could not be switched " <>
        "on, so plain HTTP is still served without a redirect. " <>
        Homelab.Settings.describe_refusal(changeset),
      %{fqdn: base}
    )

    :ok
  end

  # The same seam `VerifyPublicUrl` and the deployment page read, so a test that merely
  # ticks this loop does not open a real TLS connection to the internet.
  defp tls_probe, do: Application.get_env(:homelab, :tls_probe, Homelab.Networking.TlsProbe)
end
