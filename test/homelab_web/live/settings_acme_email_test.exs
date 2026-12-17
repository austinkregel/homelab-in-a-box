defmodule HomelabWeb.SettingsAcmeEmailTest do
  @moduledoc """
  The ACME email on Settings -> DNS & Domains -> TLS certificates: saved through the
  page's one save bar, refused with a field error when it is not an email address, and
  the reason certificates are on hold while it is unset — here and on the Domains page.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Infrastructure
  alias Homelab.Settings
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  @key "acme_email"

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)

    on_exit(fn -> Enum.each([@key, "pihole_url"], &Settings.evict/1) end)

    :ok
  end

  describe "Settings -> DNS & Domains" do
    test "the field sits in TLS certificates and says certificates wait for it", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/settings?section=dns")

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#dns-tls #setting-dns-acme-email #dns-acme-email[value='']")
      assert has_element?(view, "#dns-acme-email-missing", "not requested until this is set")
    end

    test "a valid address is a change in the save bar, and saving stores it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=dns")

      edit(view, " ops@example.com ")
      assert has_element?(view, "#settings-savebar", "ACME email")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get(@key) == "ops@example.com"
      assert Infrastructure.acme_email() == "ops@example.com"
      refute has_element?(view, "#settings-savebar")
      refute has_element?(view, "#dns-acme-email-missing")
      refute has_element?(view, "#dns-acme-email-error")
      assert has_element?(view, "#dns-acme-email[value='ops@example.com']")
      assert has_element?(view, "#flash-info", "ACME email saved.")
    end

    test "an address that is not one is refused with a field error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=dns")

      edit(view, "ops@localhost")
      view |> form("#settings-form") |> render_submit()

      assert Settings.get(@key) == nil
      assert has_element?(view, "#dns-acme-email-error", "Enter one email address")
      assert has_element?(view, "#dns-acme-email[aria-invalid='true'][value='ops@localhost']")
      # Still unsaved, so still in the save bar.
      assert has_element?(view, "#settings-savebar", "ACME email")
      assert has_element?(view, "#flash-error", "not an email address")
    end

    test "a refused address does not stop the DNS settings beside it saving", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=dns")

      view
      |> form("#settings-form", %{
        "dns" => %{@key => "not-an-email", "pihole_url" => "http://192.168.1.2:8053"}
      })
      |> render_change()

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("pihole_url") == "http://192.168.1.2:8053"
      assert Settings.get(@key) == nil
      assert has_element?(view, "#dns-acme-email-error")
      assert has_element?(view, "#settings-savebar", "ACME email")
      refute has_element?(view, "#settings-savebar", "Pi-hole URL")
    end

    test "a blank field is not a change and never clears a saved address", %{conn: conn} do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
      {:ok, view, _html} = live(conn, ~p"/settings?section=dns")

      refute has_element?(view, "#dns-acme-email-missing")

      edit(view, "")
      refute has_element?(view, "#settings-savebar")

      view |> form("#settings-form") |> render_submit()
      assert Settings.get(@key) == "ops@example.com"
    end

    test "Discard puts the saved address back and drops the error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings?section=dns")

      edit(view, "nope")
      view |> form("#settings-form") |> render_submit()
      assert has_element?(view, "#dns-acme-email-error")

      view |> element("#settings-discard") |> render_click()

      refute has_element?(view, "#dns-acme-email-error")
      assert has_element?(view, "#dns-acme-email[value='']")
    end
  end

  describe "Domains page" do
    test "says certificates are on hold, and where to set the email", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/domains?tab=domains")

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#acme-email-missing", "Certificates are on hold")

      assert has_element?(
               view,
               "#acme-email-missing #acme-email-settings-link[href='/settings?section=dns']",
               "TLS certificates"
             )
    end

    test "a member is told where, with no link to a page they cannot open", %{conn: conn} do
      member = insert(:user, role: :member)
      {:ok, view, _html} = live(log_in_user(conn, member), ~p"/domains?tab=domains")

      assert has_element?(
               view,
               "#acme-email-missing",
               "Settings › DNS & Domains › TLS certificates"
             )

      refute has_element?(view, "#acme-email-settings-link")
    end

    test "says nothing once an email is set", %{conn: conn} do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

      refute has_element?(view, "#acme-email-missing")
    end
  end

  defp edit(view, value) do
    view
    |> form("#settings-form", %{"dns" => %{@key => value}})
    |> render_change()
  end
end
