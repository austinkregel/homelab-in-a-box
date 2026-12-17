defmodule HomelabWeb.DomainsRecheckFailureTest do
  @moduledoc """
  Re-check TLS ends whether the check finishes or crashes, and a crash is reported.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  @moduletag :capture_log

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

    on_exit(fn -> Application.delete_env(:homelab, :tls_probe_result) end)

    tenant = insert(:tenant)

    insert(:domain,
      fqdn: "probe.example",
      deployment:
        insert(:deployment,
          tenant: tenant,
          app_template: insert(:app_template, name: "probe"),
          status: :running,
          domain: "probe.example"
        )
    )

    :ok
  end

  # The check runs under `Homelab.TlsProbeSupervisor`. Once every task there has exited
  # its result (or its crash) is in the page's mailbox, and `:sys.get_state/1` waits for
  # the page to handle it.
  defp await_check(view) do
    for pid <- Task.Supervisor.children(Homelab.TlsProbeSupervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
    end

    _ = :sys.get_state(view.pid)
  end

  test "a check that crashes ends, re-enables the button and says it failed", %{conn: conn} do
    # The stub hands back any staged value as the probe's answer; one the observer has no
    # clause for raises inside the check.
    Application.put_env(:homelab, :tls_probe_result, :not_a_probe_result)

    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    view |> element("#recheck-tls") |> render_click()
    await_check(view)

    assert has_element?(view, "#recheck-tls:not([disabled])", "Re-check TLS")
    assert has_element?(view, "#flash-error", "TLS re-check failed")
  end

  test "a check that finishes reloads the rows and reports nothing", %{conn: conn} do
    Application.put_env(:homelab, :tls_probe_result, :healthy)

    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    view |> element("#recheck-tls") |> render_click()
    await_check(view)

    assert has_element?(view, "#recheck-tls:not([disabled])", "Re-check TLS")
    assert has_element?(view, "#domain-probe-example [data-tls-status=valid]")
    refute has_element?(view, "#flash-error")
  end
end
