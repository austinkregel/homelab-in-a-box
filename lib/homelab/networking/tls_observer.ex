defmodule Homelab.Networking.TlsObserver do
  @moduledoc """
  Records what each domain is actually serving, so the rest of the app can read it
  instead of asking.

  `TlsProbe` answers the question; this is what writes the answer down. The distinction
  matters because the answer has readers who must not each open their own handshake —
  the Domains page renders a row per domain, and a page that probed on every view would
  put 19 TLS connections on the box each time an operator glanced at the tab.

  So the observation is state, written on `CertManager`'s pass and on the Domains page's
  re-check, and every reader reads the row. `tls_checked_at` is part of the record
  rather than an afterthought: a stored status with no age cannot be presented honestly.

  ## The certificate's status and expiry

  Each handshake is written in one update with the `tls_status` and `tls_expires_at`
  decided from it, here and nowhere else, so a pass and a re-check that see the same
  handshake record the same thing, and a row never pairs a reading with the status of
  an older one. An observation is what IS; the status also carries what the domain
  served before:

    * a valid certificate, expiring or not: `:active`, with the certificate's `notAfter`.
      A later `notAfter` than the one recorded is a renewal.
    * anything else on a `:pending` domain, which has never served a valid certificate:
      it stays `:pending`.
    * anything else on any other domain, which served one before: `:failed`, logged as
      an error on every handshake until it serves a valid certificate again. An expired
      certificate records the date it expired.

  Every domain is decided on every handshake, whatever its status, so no status is one
  the domain cannot leave.
  """

  require Logger

  alias Homelab.Networking
  alias Homelab.Networking.Domain

  @type result :: {:ok, map()} | {:error, term()}

  @typedoc "What one domain's handshake found, and whether it recorded a renewal."
  @type outcome :: %{result: result(), renewed?: boolean()}

  @doc """
  Observes every domain and records what it found, returning `%{fqdn => outcome}`.

  Concurrent with back-pressure: this is one handshake per domain against hosts that
  may not answer, and `inspect_domain/2` bounds each at 5s.
  """
  @spec observe_all() :: %{String.t() => outcome()}
  def observe_all do
    Networking.list_domains() |> observe()
  end

  @doc """
  Observes the named domains, skipping any with no `Domain` row to record against.

  Used by the Domains page's re-check, which knows fqdns rather than rows.
  """
  @spec observe_fqdns([String.t()]) :: %{String.t() => outcome()}
  def observe_fqdns(fqdns) do
    fqdns
    |> Enum.uniq()
    |> Enum.flat_map(fn fqdn ->
      case Networking.get_domain_by_fqdn(fqdn) do
        {:ok, domain} -> [domain]
        {:error, :not_found} -> []
      end
    end)
    |> observe()
  end

  defp observe(domains) do
    domains
    |> Task.async_stream(
      fn domain -> {domain.fqdn, observe_one(domain)} end,
      max_concurrency: 8,
      # Each probe bounds its own handshake, so the stream needs no deadline of its
      # own — and a killed task would drop a domain's observation silently.
      timeout: :infinity
    )
    |> Enum.reduce(%{}, fn {:ok, {fqdn, result}}, acc -> Map.put(acc, fqdn, result) end)
  end

  defp observe_one(%Domain{} = domain) do
    result =
      try do
        tls_probe().inspect_domain(domain.fqdn)
      rescue
        # `:public_key.pkix_decode_cert/2` raises on a certificate it cannot parse. One
        # unreadable certificate must not take down the pass for every other domain.
        error ->
          Logger.warning("TlsObserver: #{domain.fqdn} served an unreadable certificate")
          {:error, error}
      end

    %{result: result, renewed?: record(domain, result)}
  end

  # Returns whether the write recorded a renewal.
  defp record(domain, result) do
    certificate = certificate(domain, result)

    attrs =
      result
      |> observation()
      |> Map.merge(certificate)
      |> Map.put(:tls_checked_at, DateTime.utc_now() |> DateTime.truncate(:second))

    domain
    |> Domain.observation_changeset(attrs)
    |> Homelab.Repo.update()
    |> case do
      {:ok, _updated} ->
        renewed?(domain, certificate)

      {:error, changeset} ->
        Logger.error("TlsObserver: could not record #{domain.fqdn}: #{inspect(changeset.errors)}")

        false
    end
  end

  # Serving a certificate a browser accepts. A wildcard `*.<base>` covers every
  # subdomain the moment it is issued, so this is also how a subdomain that never had a
  # certificate of its own becomes active. The date is the certificate's own `notAfter`.
  defp certificate(domain, {:ok, %{status: status, not_after: not_after}})
       when status in [:valid, :expiring] do
    expires_at = DateTime.truncate(not_after, :second)

    if domain.tls_status != :active do
      Logger.info("TLS active for #{domain.fqdn} (expires #{DateTime.to_date(expires_at)})")
    end

    %{tls_status: :active, tls_expires_at: expires_at}
  end

  # Never served a valid certificate: ACME has not issued one for it yet, or is held
  # back. The observation written with it says what it serves instead.
  defp certificate(%{tls_status: :pending} = domain, result) do
    Logger.info("#{domain.fqdn} has not served a valid certificate yet: #{describe(result)}")
    %{}
  end

  # Served a valid certificate before and does not now.
  defp certificate(domain, result) do
    Logger.error(
      "#{domain.fqdn} is not serving a valid certificate: #{describe(result)}. " <>
        "It served one before; Traefik is not renewing or not serving it."
    )

    Map.merge(%{tls_status: :failed}, expired_at(result))
  end

  defp describe({:ok, %{status: status}}), do: inspect(status)
  defp describe({:error, reason}), do: inspect(reason)

  defp expired_at({:ok, %{status: :expired, not_after: not_after}}),
    do: %{tls_expires_at: DateTime.truncate(not_after, :second)}

  defp expired_at(_result), do: %{}

  # A pending domain's first certificate is an issue, not a renewal.
  defp renewed?(%{tls_status: :pending}, _certificate), do: false
  defp renewed?(%{tls_expires_at: nil}, _certificate), do: false

  defp renewed?(domain, %{tls_status: :active, tls_expires_at: expires_at}) do
    if DateTime.compare(expires_at, domain.tls_expires_at) == :gt do
      Logger.info("Renewed TLS for #{domain.fqdn} (expires #{DateTime.to_date(expires_at)})")
      true
    else
      false
    end
  end

  defp renewed?(_domain, _certificate), do: false

  defp observation({:ok, probe}) do
    %{
      tls_observed_status: probe.status,
      tls_matched_name: probe.matched_name,
      tls_issuer: probe.issuer
    }
  end

  # A handshake that could not be completed at all is an observation too, and a more
  # useful one than "unknown": nothing is answering on :443 for this name.
  defp observation({:error, _reason}) do
    %{tls_observed_status: :unreachable, tls_matched_name: nil, tls_issuer: nil}
  end

  # The same seam `CertManager` and the deployment page read, so a test does not open a
  # real TLS connection to the internet.
  defp tls_probe, do: Application.get_env(:homelab, :tls_probe, Homelab.Networking.TlsProbe)
end
