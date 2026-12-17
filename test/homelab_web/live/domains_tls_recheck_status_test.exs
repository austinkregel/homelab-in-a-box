defmodule HomelabWeb.DomainsTlsRecheckStatusTest do
  @moduledoc """
  Re-check TLS records a handshake the same way `CertManager`'s pass does: what the
  domain serves, and the `tls_status` and `tls_expires_at` decided from it, in one write.
  A re-checked row never shows a fresh reading beside the status and expiry of an older
  handshake.
  """
  use HomelabWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Networking.{Domain, TlsProbeStub}
  alias Homelab.Repo

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    previous = Application.get_env(:homelab, :tls_probe_result, :healthy)
    on_exit(fn -> Application.put_env(:homelab, :tls_probe_result, previous) end)

    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp insert_observed_domain(fqdn, attrs) do
    insert(
      :domain,
      [
        fqdn: fqdn,
        deployment:
          insert(:deployment,
            tenant: insert(:tenant),
            app_template: insert(:app_template),
            status: :running,
            domain: fqdn
          ),
        tls_checked_at: DateTime.add(DateTime.utc_now(), -5, :hour)
      ] ++ attrs
    )
  end

  # The check runs under `Homelab.TlsProbeSupervisor`. Once every task there has exited,
  # its reply is in the page's mailbox, and `:sys.get_state/1` waits for the page to
  # handle it.
  defp recheck(view) do
    view |> element("#recheck-tls") |> render_click()

    for pid <- Task.Supervisor.children(Homelab.TlsProbeSupervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    end

    _ = :sys.get_state(view.pid)
    :ok
  end

  test "a failed domain that serves a renewed certificate shows the renewed expiry and becomes active",
       %{conn: conn} do
    domain =
      insert_observed_domain("renewed.example.com",
        tls_status: :failed,
        tls_expires_at: DateTime.add(now(), -10, :day),
        tls_observed_status: :expired,
        tls_matched_name: "renewed.example.com",
        tls_issuer: "Let's Encrypt R3"
      )

    served = now() |> DateTime.add(80, :day) |> DateTime.add(1, :hour)

    Application.put_env(:homelab, :tls_probe_result, %{
      "renewed.example.com" =>
        {:ok, %{TlsProbeStub.healthy("renewed.example.com") | not_after: served}}
    })

    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    assert has_element?(view, "#domain-renewed-example-com", "Expired 10d ago")

    recheck(view)

    assert has_element?(view, "#domain-renewed-example-com [data-tls-status='valid']")
    assert has_element?(view, "#domain-renewed-example-com", "Expires in 80d")

    reloaded = Repo.get!(Domain, domain.id)
    assert reloaded.tls_status == :active
    assert reloaded.tls_expires_at == served
  end

  test "an active domain the re-check finds serving the default certificate is reported as having lost it",
       %{conn: conn} do
    domain =
      insert_observed_domain("lost.example.com",
        tls_status: :active,
        tls_expires_at: DateTime.add(now(), 40, :day),
        tls_observed_status: :valid,
        tls_matched_name: "lost.example.com",
        tls_issuer: "Let's Encrypt R3"
      )

    Application.put_env(:homelab, :tls_probe_result, %{"lost.example.com" => :self_signed})

    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

    log = capture_log([level: :error], fn -> recheck(view) end)

    assert has_element?(view, "#domain-lost-example-com [data-tls-status='self_signed']")
    assert has_element?(view, "#domain-lost-example-com", "Previously served a valid certificate")
    refute has_element?(view, "#domain-lost-example-com", "ACME never issued")

    assert log =~ "lost.example.com is not serving a valid certificate"
    assert Repo.get!(Domain, domain.id).tls_status == :failed
  end

  test "a pending domain the re-check finds serving the default certificate stays pending",
       %{conn: conn} do
    domain =
      insert_observed_domain("waiting.example.com",
        tls_status: :pending,
        tls_expires_at: nil,
        tls_observed_status: :unreachable
      )

    Application.put_env(:homelab, :tls_probe_result, %{"waiting.example.com" => :self_signed})

    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    recheck(view)

    assert has_element?(view, "#domain-waiting-example-com [data-tls-status='self_signed']")
    assert has_element?(view, "#domain-waiting-example-com", "ACME never issued")

    reloaded = Repo.get!(Domain, domain.id)
    assert reloaded.tls_status == :pending
    assert reloaded.tls_expires_at == nil
  end
end
