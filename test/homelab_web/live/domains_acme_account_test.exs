defmodule HomelabWeb.DomainsAcmeAccountTest do
  @moduledoc """
  The Domains page when the gateway's last ensure could not adopt the address of the Let's
  Encrypt account Traefik already holds. That ensure stops before Traefik is touched, so
  the page names the error and what to do instead of saying certificates are on hold.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Infrastructure
  alias Homelab.Services.GatewayProvisioner
  alias HomelabWeb.DaisyClasses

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

  # Runs the provisioner's ensure once, answering `result`, so the page reads it back.
  defp last_ensure(result) do
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> result end)
    start_supervised!(GatewayProvisioner)
    ExUnit.CaptureLog.capture_log(fn -> assert GatewayProvisioner.ensure_now() == result end)
  end

  describe "an acme.json that could not be adopted" do
    test "Docker could not hand it over", %{conn: conn} do
      last_ensure({:error, {:acme_account_unreadable, {:connection_error, :econnrefused}}})

      {:ok, view, html} = live(conn, ~p"/domains?tab=domains")

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#acme-account-error", "could not be read")
      assert has_element?(view, "#acme-account-error", "econnrefused")
      assert has_element?(view, "#acme-account-error", "left running as it is")
      refute has_element?(view, "#acme-email-missing")

      assert has_element?(
               view,
               "#acme-account-error #acme-account-settings-link[href='/settings?section=dns']"
             )
    end

    test "it is not in Traefik's format", %{conn: conn} do
      last_ensure({:error, {:acme_account_unparseable, {:entries, 2}}})

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

      assert has_element?(view, "#acme-account-error", "not in Traefik's format")
      refute has_element?(view, "#acme-email-missing")
    end

    test "its address is one the setting refuses", %{conn: conn} do
      last_ensure({:error, {:acme_account_email_invalid, "admin@localhost"}})

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

      assert has_element?(view, "#acme-account-error", "admin@localhost")
      refute has_element?(view, "#acme-email-missing")
    end

    test "its address could not be saved", %{conn: conn} do
      last_ensure({:error, {:acme_email_adoption_failed, "ops@example.com", :timeout}})

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

      assert has_element?(view, "#acme-account-error", "ops@example.com")
      refute has_element?(view, "#acme-email-missing")
    end

    test "a member is told where, with no link to a page they cannot open", %{conn: conn} do
      last_ensure({:error, {:acme_account_email_invalid, "admin@localhost"}})
      member = insert(:user, role: :member)

      {:ok, view, _html} = live(log_in_user(conn, member), ~p"/domains?tab=domains")

      assert has_element?(
               view,
               "#acme-account-error",
               "Settings › DNS & Domains › TLS certificates"
             )

      refute has_element?(view, "#acme-account-settings-link")
    end

    # Adoption runs only while no email is set, so an error from before the operator set
    # one no longer describes anything.
    test "says nothing once an email is set", %{conn: conn} do
      last_ensure({:error, {:acme_account_email_invalid, "admin@localhost"}})
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

      refute has_element?(view, "#acme-account-error")
      refute has_element?(view, "#acme-email-missing")
    end
  end

  describe "any other last ensure" do
    test "an ensure that succeeded leaves the hold notice", %{conn: conn} do
      last_ensure({:ok, :already_running})

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

      assert has_element?(view, "#acme-email-missing", "Certificates are on hold")
      refute has_element?(view, "#acme-account-error")
    end

    test "an ensure that failed for another reason leaves the hold notice", %{conn: conn} do
      last_ensure({:error, :dns_token_missing})

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

      assert has_element?(view, "#acme-email-missing")
      refute has_element?(view, "#acme-account-error")
    end
  end
end
