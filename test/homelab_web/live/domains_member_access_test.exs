defmodule HomelabWeb.DomainsMemberAccessTest do
  @moduledoc """
  Domains & DNS is open to members, to read. Changing a zone, a domain or a record, and
  syncing zones from the registrar, are an administrator's: a member is not offered those
  controls, and the server refuses each of those events from a member with an error flash
  and changes nothing, here or at the DNS provider.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Deployments
  alias Homelab.Networking

  setup :set_mox_global
  setup :verify_on_exit!

  @refused "Only an administrator can change domains and DNS."

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    test_pid = self()

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _attrs ->
      send(test_pid, :dns_pushed)
      {:ok, %{id: "rec_1"}}
    end)
    |> stub(:update_record, fn _zone, _id, _attrs ->
      send(test_pid, :dns_pushed)
      {:ok, %{id: "rec_1"}}
    end)

    Homelab.Mocks.RegistrarProvider
    |> stub(:driver_id, fn -> "registrar" end)
    |> stub(:list_domains, fn ->
      send(test_pid, :registrar_listed)
      {:ok, [%{name: "synced.example", provider_zone_id: "z_1"}]}
    end)

    zone = insert(:dns_zone, name: "home.example", provider: "manual")

    record =
      insert(:dns_record, dns_zone: zone, name: "nas", value: "10.0.0.1", managed: false)

    deployment = insert(:deployment, status: :running, domain: nil)

    {:ok, zone: zone, record: record, deployment: deployment}
  end

  defp record_params(zone, name, value) do
    %{
      "record" => %{
        "dns_zone_id" => to_string(zone.id),
        "name" => name,
        "type" => "A",
        "value" => value,
        "ttl" => "300",
        "scope" => "public"
      }
    }
  end

  describe "a member" do
    setup %{conn: conn} do
      {:ok, conn: log_in_user(conn, insert(:user, role: :member))}
    end

    test "can open the page and read every tab", %{conn: conn, zone: zone, record: record} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      assert has_element?(view, "#zone-#{zone.id}")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")
      assert has_element?(view, "#record-#{record.id}")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
      assert has_element?(view, "#domains-sections")
    end

    test "is not offered the controls that change DNS", %{conn: conn, zone: zone, record: record} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      refute has_element?(view, "#sync-registrar")
      refute has_element?(view, "#add-zone")
      refute has_element?(view, "#zone-#{zone.id}-menu")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
      refute has_element?(view, "#add-domain")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")
      refute has_element?(view, "#add-record")
      refute has_element?(view, "#record-#{record.id}-menu")
    end

    test "is refused a zone sent to the server, and none is created", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")

      render_hook(view, "save_zone", %{
        "zone" => %{"name" => "evil.example", "provider" => "manual"}
      })

      assert {:error, :not_found} = Networking.get_dns_zone_by_name("evil.example")
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused a zone edit, and the zone keeps its provider", %{conn: conn, zone: zone} do
      {:ok, view, _html} = live(conn, ~p"/domains")

      render_hook(view, "open_edit_zone", %{"id" => to_string(zone.id)})
      render_hook(view, "save_zone", %{"zone" => %{"provider" => "cloudflare"}})

      assert {:ok, %{provider: "manual"}} = Networking.get_dns_zone(zone.id)
      assert has_element?(view, "#flash-error", @refused)
      refute has_element?(view, "#zone-dialog")
    end

    test "is refused deleting a zone, and it stays", %{conn: conn, zone: zone, record: record} do
      {:ok, view, _html} = live(conn, ~p"/domains")

      render_hook(view, "delete_zone", %{"id" => to_string(zone.id)})

      assert {:ok, _} = Networking.get_dns_zone(zone.id)
      assert {:ok, _} = Networking.get_dns_record(record.id)
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused assigning a domain, and the deployment keeps none", %{
      conn: conn,
      zone: zone,
      deployment: deployment
    } do
      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")

      render_hook(view, "save_domain", %{
        "add_domain" => %{
          "deployment_id" => to_string(deployment.id),
          "domain" => "taken.home.example",
          "dns_zone_id" => to_string(zone.id)
        }
      })

      assert {:ok, %{domain: nil}} = Deployments.get_deployment(deployment.id)
      assert {:error, :not_found} = Networking.get_domain_by_fqdn("taken.home.example")
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused a new record, and nothing is created or published", %{
      conn: conn,
      zone: zone
    } do
      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")

      render_hook(view, "save_record", record_params(zone, "evil", "10.6.6.6"))

      refute Enum.any?(Networking.list_dns_records_for_zone(zone.id), &(&1.name == "evil"))
      refute_received :dns_pushed
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused editing a record, and it keeps its value", %{
      conn: conn,
      zone: zone,
      record: record
    } do
      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")

      render_hook(view, "open_edit_record", %{"id" => to_string(record.id)})
      render_hook(view, "save_record", record_params(zone, "nas", "10.6.6.6"))

      assert {:ok, %{value: "10.0.0.1"}} = Networking.get_dns_record(record.id)
      refute_received :dns_pushed
      assert has_element?(view, "#flash-error", @refused)
      refute has_element?(view, "#record-dialog")
    end

    test "is refused deleting a record, and it stays", %{conn: conn, record: record} do
      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")

      render_hook(view, "delete_record", %{"id" => to_string(record.id)})

      assert {:ok, _} = Networking.get_dns_record(record.id)
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused a registrar sync, and no zone is imported", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")

      render_hook(view, "sync_registrar", %{})
      # The sync runs from a message the handler sends itself; this round-trip comes
      # after it.
      render(view)

      refute_received :registrar_listed
      assert {:error, :not_found} = Networking.get_dns_zone_by_name("synced.example")
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused the add dialogs", %{conn: conn} do
      for event <- ~w(open_add_zone open_add_domain open_add_record) do
        {:ok, view, _html} = live(conn, ~p"/domains")
        render_hook(view, event, %{})

        assert has_element?(view, "#flash-error", @refused), "#{event} was not refused"
        refute has_element?(view, "#zone-dialog")
        refute has_element?(view, "#domain-dialog")
        refute has_element?(view, "#record-dialog")
      end
    end
  end

  describe "an administrator" do
    test "is offered the controls that change DNS", %{conn: conn, zone: zone, record: record} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      assert has_element?(view, "#sync-registrar")
      assert has_element?(view, "#add-zone")
      assert has_element?(view, "#zone-#{zone.id}-delete")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
      assert has_element?(view, "#add-domain")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")
      assert has_element?(view, "#add-record")
      assert has_element?(view, "#record-#{record.id}-edit")
    end

    test "creates a zone", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")

      view |> element("#add-zone") |> render_click()

      view
      |> form("#add-zone-form", %{"zone" => %{"name" => "new.example", "provider" => "manual"}})
      |> render_submit()

      assert has_element?(view, "#flash-info", "Zone created")
      assert {:ok, _} = Networking.get_dns_zone_by_name("new.example")
    end

    test "syncs zones from the registrar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")

      view |> element("#sync-registrar") |> render_click()
      render(view)

      assert_received :registrar_listed
      assert {:ok, _} = Networking.get_dns_zone_by_name("synced.example")
    end
  end
end
