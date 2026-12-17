defmodule Homelab.Services.CertManager do
  @moduledoc """
  Records what certificate each domain is serving, from a TLS handshake.

  Traefik orders and renews certificates itself, for every router that names a resolver.
  Each pass observes every domain (`Homelab.Networking.TlsObserver`, which the Domains
  page reads) and then keeps each domain's `tls_status` and `tls_expires_at` from that
  observation:

    * a valid certificate, expiring or not: `:active`, with the certificate's `notAfter`.
      A later `notAfter` than the one recorded is counted as a renewal.
    * anything else on a `:pending` domain, which has never served a valid certificate:
      it stays `:pending`.
    * anything else on any other domain, which served one before: `:failed`, logged as
      an error on every pass until it serves a valid certificate again. An expired
      certificate records the date it expired.

  Every domain is decided on every pass, whatever its status, so no status is one the
  domain cannot leave.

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

  alias Homelab.Networking
  alias Homelab.Networking.TlsObserver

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
      # FIRST, and once. Every domain's observation is recorded here, which is what the
      # Domains page reads — it does not probe for itself. The decisions below are then
      # made from those observations rather than from a second round of handshakes.
      observations = TlsObserver.observe_all()

      renewed = record_certificates(observations)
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
          # `:valid`. Renewal is `renew_certs/2`'s job, not this latch's.
          {:ok, %{status: status}} when status in [:valid, :expiring] ->
            Homelab.Infrastructure.enforce_tls!()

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

  # The same seam `VerifyPublicUrl` and the deployment page read, so a test that merely
  # ticks this loop does not open a real TLS connection to the internet.
  defp tls_probe, do: Application.get_env(:homelab, :tls_probe, Homelab.Networking.TlsProbe)

  # Decides every domain's `tls_status` and `tls_expires_at` from this pass's
  # observations, and returns how many were renewed. A domain created after the observer
  # listed the domains has no observation yet; the next pass observes it.
  defp record_certificates(observations) do
    Networking.list_domains()
    |> Enum.count(fn domain ->
      case Map.fetch(observations, domain.fqdn) do
        {:ok, result} -> record_certificate(domain, result)
        :error -> false
      end
    end)
  end

  # Serving a certificate a browser accepts. A wildcard `*.<base>` covers every
  # subdomain the moment it is issued, so this is also how a subdomain that never had a
  # certificate of its own becomes active. The date is the certificate's own `notAfter`.
  defp record_certificate(domain, {:ok, %{status: status, not_after: not_after}})
       when status in [:valid, :expiring] do
    expires_at = DateTime.truncate(not_after, :second)

    if domain.tls_status != :active do
      Logger.info("TLS active for #{domain.fqdn} (expires #{DateTime.to_date(expires_at)})")
    end

    update(domain, %{tls_status: :active, tls_expires_at: expires_at})
    renewed?(domain, expires_at)
  end

  # Never served a valid certificate: ACME has not issued one for it yet, or is held
  # back. The observation the Domains page shows says what it serves instead.
  defp record_certificate(%{tls_status: :pending} = domain, result) do
    Logger.info("#{domain.fqdn} has not served a valid certificate yet: #{describe(result)}")
    false
  end

  # Served a valid certificate before and does not now.
  defp record_certificate(domain, result) do
    Logger.error(
      "#{domain.fqdn} is not serving a valid certificate: #{describe(result)}. " <>
        "It served one before; Traefik is not renewing or not serving it."
    )

    update(domain, Map.merge(%{tls_status: :failed}, expired_at(result)))
    false
  end

  defp describe({:ok, %{status: status}}), do: inspect(status)
  defp describe({:error, reason}), do: inspect(reason)

  defp expired_at({:ok, %{status: :expired, not_after: not_after}}),
    do: %{tls_expires_at: DateTime.truncate(not_after, :second)}

  defp expired_at(_result), do: %{}

  defp renewed?(%{tls_status: :pending}, _expires_at), do: false
  defp renewed?(%{tls_expires_at: nil}, _expires_at), do: false

  defp renewed?(domain, expires_at) do
    if DateTime.compare(expires_at, domain.tls_expires_at) == :gt do
      Logger.info("Renewed TLS for #{domain.fqdn} (expires #{DateTime.to_date(expires_at)})")
      true
    else
      false
    end
  end

  defp update(domain, attrs) do
    case Networking.update_domain(domain, attrs) do
      {:ok, _domain} ->
        :ok

      {:error, changeset} ->
        Logger.error(
          "CertManager: could not record #{domain.fqdn}'s certificate: " <>
            inspect(changeset.errors)
        )

        :error
    end
  end
end
