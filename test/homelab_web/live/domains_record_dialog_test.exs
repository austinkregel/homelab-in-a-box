defmodule HomelabWeb.DomainsRecordDialogTest do
  @moduledoc """
  The DNS record dialog adds a record from Add record and changes one from its Edit
  record… action. The dialog says which it is doing, and saving does that: an edit
  updates the record it opened, and closing an edit leaves nothing behind for the next
  Add record.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Networking

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _attrs -> {:ok, %{id: "rec_1"}} end)

    zone = insert(:dns_zone, name: "home.example")

    record =
      insert(:dns_record, dns_zone: zone, name: "nas", value: "10.0.0.1", managed: false)

    {:ok, zone: zone, record: record}
  end

  defp params(zone, name, value) do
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

  test "Edit record… opens the dialog as an edit of that record", %{conn: conn, record: record} do
    {:ok, view, _html} = live(conn, ~p"/domains?tab=records")

    view |> element("#record-#{record.id}-edit") |> render_click()

    assert has_element?(view, "#record-dialog-title", "Edit DNS record")
    refute has_element?(view, "#record-dialog-title", "Add DNS record")
    assert has_element?(view, ~s(#add-record-form input[name="record[name]"][value="nas"]))
  end

  test "Add record opens the dialog as a new record", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/domains?tab=records")

    view |> element("#add-record") |> render_click()

    assert has_element?(view, "#record-dialog-title", "Add DNS record")
  end

  test "Add record after a cancelled edit adds a record and leaves the edited one alone", %{
    conn: conn,
    zone: zone,
    record: record
  } do
    {:ok, view, _html} = live(conn, ~p"/domains?tab=records")

    view |> element("#record-#{record.id}-edit") |> render_click()
    view |> element("#add-record-form-cancel") |> render_click()
    refute has_element?(view, "#record-dialog")

    view |> element("#add-record") |> render_click()
    assert has_element?(view, "#record-dialog-title", "Add DNS record")

    view |> form("#add-record-form", params(zone, "printer", "10.0.0.9")) |> render_submit()

    assert has_element?(view, "#flash-info", "DNS record created")
    assert {:ok, %{name: "nas", value: "10.0.0.1"}} = Networking.get_dns_record(record.id)

    assert Enum.any?(
             Networking.list_dns_records_for_zone(zone.id),
             &(&1.name == "printer" and &1.value == "10.0.0.9")
           )
  end
end
