defmodule Homelab.Services.CertManagerTest do
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox
  import Homelab.Factory

  alias Homelab.Services.CertManager

  setup :set_mox_global
  setup :verify_on_exit!

  describe "init/1" do
    test "starts with default state" do
      start_supervised!({CertManager, enabled: false})
      status = CertManager.status()

      assert status.last_check_at == nil
      assert status.renewed_count == 0
    end
  end

  describe "certificate renewal" do
    test "renews expiring certificates" do
      deployment = insert(:deployment)
      expiring_date = DateTime.utc_now() |> DateTime.add(10, :day) |> DateTime.truncate(:second)

      insert(:domain,
        deployment: deployment,
        tls_status: :active,
        tls_expires_at: expiring_date,
        fqdn: "expiring.homelab.local"
      )

      # The stub serves a certificate 60 days out, later than the one recorded.
      start_supervised!({CertManager, enabled: false, interval: :timer.hours(1)})
      check_now_and_wait()

      status = CertManager.status()
      assert status.renewed_count == 1
    end

    test "marks a domain failed when it stops serving a valid certificate" do
      deployment = insert(:deployment)
      expiring_date = DateTime.utc_now() |> DateTime.add(5, :day) |> DateTime.truncate(:second)

      domain =
        insert(:domain,
          deployment: deployment,
          tls_status: :active,
          tls_expires_at: expiring_date,
          fqdn: "failing.homelab.local"
        )

      previous = Application.get_env(:homelab, :tls_probe_result, :healthy)
      on_exit(fn -> Application.put_env(:homelab, :tls_probe_result, previous) end)
      Application.put_env(:homelab, :tls_probe_result, :self_signed)

      start_supervised!({CertManager, enabled: false, interval: :timer.hours(1)})

      log =
        capture_log(fn ->
          check_now_and_wait()
        end)

      assert log =~ "failing.homelab.local is not serving a valid certificate: :self_signed"

      status = CertManager.status()
      assert status.renewed_count == 0

      updated_domain = Homelab.Repo.get!(Homelab.Networking.Domain, domain.id)
      assert updated_domain.tls_status == :failed
    end

    test "records the expiry the domain is actually serving, not one 90 days out" do
      deployment = insert(:deployment)
      expiring_date = DateTime.utc_now() |> DateTime.add(10, :day) |> DateTime.truncate(:second)

      domain =
        insert(:domain,
          deployment: deployment,
          tls_status: :active,
          tls_expires_at: expiring_date,
          fqdn: "expiring.homelab.local"
        )

      start_supervised!({CertManager, enabled: false, interval: :timer.hours(1)})
      check_now_and_wait()

      # The stub serves a certificate 60 days out.
      reloaded = Homelab.Repo.get!(Homelab.Networking.Domain, domain.id)
      assert DateTime.diff(reloaded.tls_expires_at, DateTime.utc_now(), :day) in 59..60
    end

    test "does not count a renewal when the served certificate did not change" do
      deployment = insert(:deployment)
      previous = Application.get_env(:homelab, :tls_probe_result, :healthy)
      on_exit(fn -> Application.put_env(:homelab, :tls_probe_result, previous) end)

      served = DateTime.utc_now() |> DateTime.add(10, :day) |> DateTime.truncate(:second)

      insert(:domain,
        deployment: deployment,
        tls_status: :active,
        tls_expires_at: served,
        fqdn: "stuck.homelab.local"
      )

      # The handshake still shows the certificate we already had -- ACME did not issue.
      Application.put_env(
        :homelab,
        :tls_probe_result,
        {:ok,
         %{Homelab.Networking.TlsProbeStub.healthy("stuck.homelab.local") | not_after: served}}
      )

      start_supervised!({CertManager, enabled: false, interval: :timer.hours(1)})
      check_now_and_wait()

      assert CertManager.status().renewed_count == 0
    end
  end

  describe "pending domains" do
    setup do
      previous = Application.get_env(:homelab, :tls_probe_result, :healthy)
      on_exit(fn -> Application.put_env(:homelab, :tls_probe_result, previous) end)
      :ok
    end

    # A subdomain under a wildcard never needs a certificate of its own, so it becomes
    # active the moment the wildcard is served for it.
    test "records a domain already covered by a wildcard" do
      deployment = insert(:deployment)

      domain =
        insert(:domain,
          deployment: deployment,
          tls_status: :pending,
          tls_expires_at: nil,
          fqdn: "grafana.homelab.local"
        )

      Application.put_env(:homelab, :tls_probe_result, :wildcard)

      start_supervised!({CertManager, enabled: false, interval: :timer.hours(1)})
      check_now_and_wait()

      reloaded = Homelab.Repo.get!(Homelab.Networking.Domain, domain.id)
      assert reloaded.tls_status == :active
      assert DateTime.diff(reloaded.tls_expires_at, DateTime.utc_now(), :day) in 59..60
    end

    test "leaves a domain serving the default certificate pending" do
      deployment = insert(:deployment)

      domain =
        insert(:domain,
          deployment: deployment,
          tls_status: :pending,
          tls_expires_at: nil,
          fqdn: "new.homelab.local"
        )

      Application.put_env(:homelab, :tls_probe_result, :self_signed)

      start_supervised!({CertManager, enabled: false, interval: :timer.hours(1)})
      capture_log(&check_now_and_wait/0)

      reloaded = Homelab.Repo.get!(Homelab.Networking.Domain, domain.id)
      assert reloaded.tls_status == :pending
    end
  end

  describe "TLS enforcement latch" do
    setup do
      previous = Application.get_env(:homelab, :tls_probe_result, :healthy)
      on_exit(fn -> Application.put_env(:homelab, :tls_probe_result, previous) end)
      :ok
    end

    test "stays off while the domain serves Traefik's self-signed default" do
      Application.put_env(:homelab, :tls_probe_result, :self_signed)

      pid = start_supervised!({CertManager, enabled: false})
      send(pid, :check_certs)
      _ = :sys.get_state(pid)

      refute Homelab.Infrastructure.tls_enforced?()
    end

    # A handshake that cannot be completed is the ordinary state during propagation —
    # nothing is listening on 443 for a name that does not resolve yet.
    test "stays off when the certificate cannot be read at all" do
      Application.put_env(:homelab, :tls_probe_result, {:error, :timeout})

      pid = start_supervised!({CertManager, enabled: false})
      send(pid, :check_certs)
      _ = :sys.get_state(pid)

      refute Homelab.Infrastructure.tls_enforced?()
    end

    test "latches on once a real certificate is served" do
      Application.put_env(:homelab, :tls_probe_result, :healthy)

      pid = start_supervised!({CertManager, enabled: false})
      send(pid, :check_certs)
      _ = :sys.get_state(pid)

      assert Homelab.Infrastructure.tls_enforced?()
    end

    # The point of the latch: a cert that breaks later must raise alarms, never quietly
    # put the control plane back on plain HTTP for whoever is on the network.
    test "a later failure does not clear an already-set latch" do
      Application.put_env(:homelab, :tls_probe_result, :healthy)
      pid = start_supervised!({CertManager, enabled: false})
      send(pid, :check_certs)
      _ = :sys.get_state(pid)
      assert Homelab.Infrastructure.tls_enforced?()

      Application.put_env(:homelab, :tls_probe_result, :self_signed)
      send(pid, :check_certs)
      _ = :sys.get_state(pid)

      assert Homelab.Infrastructure.tls_enforced?()
    end
  end

  describe "handle_info :check_certs with no gateway" do
    test "does not crash when gateway is nil" do
      pid = start_supervised!({CertManager, enabled: false})
      send(pid, :check_certs)
      _ = :sys.get_state(pid)
      assert Process.alive?(pid)
    end
  end

  describe "status/0" do
    test "returns expected map shape" do
      start_supervised!({CertManager, enabled: false})
      status = CertManager.status()

      assert is_map(status)
      assert Map.has_key?(status, :last_check_at)
      assert Map.has_key?(status, :renewed_count)
      assert Map.has_key?(status, :interval)
      assert Map.has_key?(status, :enabled)
      assert status.enabled == false
    end
  end

  # `check_now/0` is a cast whose handler sends `:check_certs` to the manager itself.
  # The first `:sys.get_state/1` returns once the cast is handled, which puts
  # `:check_certs` in the mailbox ahead of the second; that one returns once the check
  # has run.
  defp check_now_and_wait do
    CertManager.check_now()
    _ = :sys.get_state(CertManager)
    _ = :sys.get_state(CertManager)
    :ok
  end
end
