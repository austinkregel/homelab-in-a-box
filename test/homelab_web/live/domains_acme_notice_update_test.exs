defmodule HomelabWeb.DomainsAcmeNoticeUpdateTest do
  @moduledoc """
  The Domains tab's ACME notices follow what they are read from while the page is open:
  the gateway provisioner's last ensure, which it repeats on its own interval, and the
  ACME email setting.
  """
  use HomelabWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Infrastructure
  alias Homelab.Services.GatewayProvisioner

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    prev_gateway = Application.get_env(:homelab, :gateway)
    prev_ensurer = Application.get_env(:homelab, :ingress_proxy_ensurer)
    Application.put_env(:homelab, :gateway, Homelab.Gateways.Traefik)

    on_exit(fn ->
      restore(:gateway, prev_gateway)
      restore(:ingress_proxy_ensurer, prev_ensurer)
      Homelab.Settings.evict(Infrastructure.acme_email_setting())
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:homelab, key)
  defp restore(key, val), do: Application.put_env(:homelab, key, val)

  # Has the provisioner run one ensure that answers `result`, as its interval tick would.
  defp ensure_answers(result) do
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> result end)

    ExUnit.CaptureLog.capture_log(fn -> assert GatewayProvisioner.ensure_now() == result end)
  end

  test "an ensure that fails on the account replaces the hold notice", %{conn: conn} do
    start_supervised!(GatewayProvisioner)
    ensure_answers({:ok, :already_running})
    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    assert has_element?(view, "#acme-email-missing")
    refute has_element?(view, "#acme-account-error")

    ensure_answers({:error, {:acme_account_email_invalid, "admin@localhost"}})

    assert has_element?(view, "#acme-account-error", "admin@localhost")
    refute has_element?(view, "#acme-email-missing")
  end

  test "an ensure that gets past the account clears the error", %{conn: conn} do
    start_supervised!(GatewayProvisioner)
    ensure_answers({:error, {:acme_account_unparseable, {:entries, 2}}})
    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    assert has_element?(view, "#acme-account-error")

    ensure_answers({:ok, :already_running})

    refute has_element?(view, "#acme-account-error")
    assert has_element?(view, "#acme-email-missing")
  end

  test "saving an ACME email clears both notices", %{conn: conn} do
    start_supervised!(GatewayProvisioner)
    ensure_answers({:error, {:acme_account_email_invalid, "admin@localhost"}})
    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    assert has_element?(view, "#acme-account-error")

    {:ok, _} = Infrastructure.put_acme_email("ops@example.com")

    refute has_element?(view, "#acme-account-error")
    refute has_element?(view, "#acme-email-missing")
  end
end
