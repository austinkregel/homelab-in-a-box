defmodule Homelab.Services.CertManagerHandshakeTest do
  @moduledoc """
  `CertManager` keeps each domain's `tls_status` and `tls_expires_at` from the TLS
  handshake alone, for every domain on every pass, whatever status the row was left in.

  `async: false`: the probe's staged answer is global app env (`TlsProbeStub`), and the
  gateway mock is global so the manager's process can see it.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox
  import Homelab.Factory

  alias Homelab.Networking.Domain
  alias Homelab.Networking.TlsProbeStub
  alias Homelab.Services.CertManager

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    previous = Application.get_env(:homelab, :tls_probe_result, :healthy)
    on_exit(fn -> Application.put_env(:homelab, :tls_probe_result, previous) end)
    :ok
  end

  defp stage(fqdn, result),
    do: Application.put_env(:homelab, :tls_probe_result, %{fqdn => result})

  defp seconds_from_now(days),
    do: DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.truncate(:second)

  defp run_pass do
    pid = start_supervised!({CertManager, enabled: false, interval: :timer.hours(1)})
    send(pid, :check_certs)
    _ = :sys.get_state(pid)
    :ok
  end

  defp reload(domain), do: Repo.get!(Domain, domain.id)

  test "a domain left :failed becomes active again once it serves a valid certificate" do
    served = seconds_from_now(70)

    domain =
      insert(:domain,
        fqdn: "stranded.homelab.local",
        tls_status: :failed,
        tls_expires_at: seconds_from_now(5)
      )

    stage("stranded.homelab.local", {:ok, %{TlsProbeStub.healthy("x") | not_after: served}})

    run_pass()

    reloaded = reload(domain)
    assert reloaded.tls_status == :active
    assert reloaded.tls_expires_at == served
  end

  test "an active domain no longer serving a valid certificate is marked failed and logged as an error" do
    domain =
      insert(:domain,
        fqdn: "lost.homelab.local",
        tls_status: :active,
        tls_expires_at: seconds_from_now(60)
      )

    stage("lost.homelab.local", :self_signed)

    log = capture_log([level: :error], &run_pass/0)

    assert log =~ "lost.homelab.local"
    assert log =~ "self_signed"
    assert reload(domain).tls_status == :failed
  end

  test "a failed domain whose handshake cannot complete stays failed and is logged again" do
    domain = insert(:domain, fqdn: "down.homelab.local", tls_status: :failed)

    stage("down.homelab.local", {:error, {:handshake_failed, :econnrefused}})

    log = capture_log([level: :error], &run_pass/0)

    assert log =~ "down.homelab.local"
    assert log =~ "econnrefused"
    assert reload(domain).tls_status == :failed
  end

  test "an expired certificate records the date it expired" do
    expired_at = seconds_from_now(-3)

    domain =
      insert(:domain,
        fqdn: "old.homelab.local",
        tls_status: :active,
        tls_expires_at: seconds_from_now(-40)
      )

    stage(
      "old.homelab.local",
      {:ok, %{TlsProbeStub.healthy("x") | status: :expired, not_after: expired_at}}
    )

    capture_log(&run_pass/0)

    reloaded = reload(domain)
    assert reloaded.tls_status == :failed
    assert reloaded.tls_expires_at == expired_at
  end

  test "a pending domain serving the default certificate stays pending without asking the gateway" do
    domain = insert(:domain, fqdn: "new.homelab.local", tls_status: :pending)

    stage("new.homelab.local", :self_signed)

    # No expectation on `Homelab.Mocks.Gateway`: Mox fails the pass if anything asks it.
    capture_log(&run_pass/0)

    reloaded = reload(domain)
    assert reloaded.tls_status == :pending
    assert reloaded.tls_expires_at == nil
  end

  test "a pending domain serving a valid certificate becomes active with its served expiry" do
    served = seconds_from_now(80)
    domain = insert(:domain, fqdn: "issued.homelab.local", tls_status: :pending)

    stage("issued.homelab.local", {:ok, %{TlsProbeStub.healthy("x") | not_after: served}})

    run_pass()

    reloaded = reload(domain)
    assert reloaded.tls_status == :active
    assert reloaded.tls_expires_at == served
    assert CertManager.status().renewed_count == 0
  end

  test "an active domain whose served certificate moved forward is counted as renewed" do
    renewed = seconds_from_now(85)

    domain =
      insert(:domain,
        fqdn: "renewed.homelab.local",
        tls_status: :active,
        tls_expires_at: seconds_from_now(10)
      )

    stage("renewed.homelab.local", {:ok, %{TlsProbeStub.healthy("x") | not_after: renewed}})

    run_pass()

    assert reload(domain).tls_expires_at == renewed
    assert CertManager.status().renewed_count == 1
  end
end
