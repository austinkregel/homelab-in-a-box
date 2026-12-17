defmodule HomelabWeb.DomainsTlsObserverEdgesTest do
  @moduledoc """
  The Domains page's TLS column and re-check, where the observer's write meets an
  expired certificate on a pending domain, a write that fails, and a domain deleted
  while it is being checked.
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

  defp stage(staged), do: Application.put_env(:homelab, :tls_probe_result, staged)

  defp insert_domain(fqdn, attrs) do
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
          )
      ] ++ attrs
    )
  end

  # The check runs under `Homelab.TlsProbeSupervisor`. Once every task there has exited,
  # its reply is in the page's mailbox, and `:sys.get_state/1` waits for the page to
  # handle it.
  defp await_check(view) do
    for pid <- Task.Supervisor.children(Homelab.TlsProbeSupervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    end

    _ = :sys.get_state(view.pid)
    :ok
  end

  defp recheck(view) do
    view |> element("#recheck-tls") |> render_click()
    await_check(view)
  end

  test "a pending domain serving an expired certificate shows when it expired", %{conn: conn} do
    expired_at =
      DateTime.utc_now() |> DateTime.add(-3, :day) |> DateTime.truncate(:second)

    domain = insert_domain("stale.example.com", tls_status: :pending, tls_expires_at: nil)

    stage(%{
      "stale.example.com" =>
        {:ok,
         %{
           TlsProbeStub.healthy("stale.example.com")
           | status: :expired,
             not_after: expired_at,
             days_remaining: -3
         }}
    })

    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    recheck(view)

    assert has_element?(view, "#domain-stale-example-com [data-tls-status='expired']")
    assert has_element?(view, "#domain-stale-example-com", "Expired 3d ago")

    reloaded = Repo.get!(Domain, domain.id)
    assert reloaded.tls_status == :pending
    assert reloaded.tls_expires_at == expired_at
  end

  test "a re-check whose write fails says which domain was not recorded", %{conn: conn} do
    insert_domain("refused.example.com", tls_status: :pending)
    insert_domain("recorded.example.com", tls_status: :pending)

    stage(%{
      "refused.example.com" =>
        {:ok, %{TlsProbeStub.healthy("refused.example.com") | status: :revoked}}
    })

    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    capture_log(fn -> recheck(view) end)

    assert has_element?(view, "#flash-error", "refused.example.com")
    assert has_element?(view, "#domain-recorded-example-com [data-tls-status='valid']")
    assert has_element?(view, "#recheck-tls:not([disabled])", "Re-check TLS")
  end

  test "a domain deleted during a re-check is dropped without an error", %{conn: conn} do
    domain = insert_domain("leaving.example.com", tls_status: :pending)

    test = self()
    stage(%{"leaving.example.com" => {:held, test, :healthy}})

    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    view |> element("#recheck-tls") |> render_click()
    assert_receive {:tls_probe_held, "leaving.example.com", probe}

    Repo.delete!(domain)
    send(probe, :release_tls_probe)
    await_check(view)

    refute has_element?(view, "#flash-error")
    # The deployment still names the domain; with its row gone it has nothing recorded.
    assert has_element?(view, "#domain-leaving-example-com [data-tls-status='untracked']")
    assert has_element?(view, "#recheck-tls:not([disabled])", "Re-check TLS")
  end
end
