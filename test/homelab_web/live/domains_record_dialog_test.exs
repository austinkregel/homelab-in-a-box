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

  describe "the fields of MX and SRV" do
    setup %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")
      view |> element("#add-record") |> render_click()
      {:ok, view: view}
    end

    defp pick(view, type),
      do: view |> form("#add-record-form", record: %{type: type}) |> render_change()

    defp shown(view) do
      for field <- ~w(priority weight port), has_element?(view, "#record_#{field}"), do: field
    end

    test "show for the type that has them", %{view: view} do
      assert shown(view) == []
      pick(view, "SRV")
      assert shown(view) == ["priority", "weight", "port"]
      pick(view, "MX")
      assert shown(view) == ["priority"]
      pick(view, "A")
      assert shown(view) == []
    end

    test "are saved and sent to the provider", %{view: view, zone: zone} do
      test = self()

      expect(Homelab.Mocks.DnsProvider, :create_record, fn _zone, attrs ->
        send(test, {:created, attrs})
        {:ok, %{id: "rec_srv"}}
      end)

      pick(view, "SRV")

      view
      |> form("#add-record-form",
        record: %{
          dns_zone_id: zone.id,
          name: "_imaps._tcp",
          type: "SRV",
          value: "mail.home.example",
          priority: 0,
          weight: 1,
          port: 993
        }
      )
      |> render_submit()

      assert has_element?(view, "#flash-info", "DNS record created")
      assert_received {:created, %{type: "SRV", priority: 0, weight: 1, port: 993}}

      assert [record] =
               for(r <- Networking.list_dns_records_for_zone(zone.id), r.type == "SRV", do: r)

      assert {record.priority, record.weight, record.port} == {0, 1, 993}
      assert has_element?(view, "#record-#{record.id}-value", "0 1 993 mail.home.example")
    end

    test "are checked before anything is saved", %{view: view, zone: zone} do
      pick(view, "MX")

      view
      |> form("#add-record-form",
        record: %{dns_zone_id: zone.id, name: "@", type: "MX", value: "mail.home.example"}
      )
      |> render_submit()

      assert has_element?(view, "#add-record-form", "can't be blank")
      refute Enum.any?(Networking.list_dns_records_for_zone(zone.id), &(&1.type == "MX"))
    end
  end

  test "changing an MX record to another type drops its priority", context do
    record =
      insert(:dns_record,
        dns_zone: context.zone,
        name: "old-mail",
        type: "MX",
        value: "mail.home.example",
        priority: 10
      )

    {:ok, view, _html} = live(context.conn, ~p"/domains?tab=records")
    view |> element("#record-#{record.id}-edit") |> render_click()
    assert has_element?(view, "#record_priority[value='10']")

    view |> form("#add-record-form", record: %{type: "CNAME"}) |> render_change()
    view |> form("#add-record-form", record: %{type: "CNAME"}) |> render_submit()

    assert {:ok, %{type: "CNAME", priority: nil}} = Networking.get_dns_record(record.id)
  end

  test "a record with an owner says whose it is, and can't be changed by hand", context do
    record =
      insert(:dns_record,
        dns_zone: context.zone,
        name: "@",
        type: "MX",
        value: "mail.home.example",
        priority: 10,
        owner: "mail:1"
      )

    {:ok, view, _html} = live(context.conn, ~p"/domains?tab=records")

    assert has_element?(view, "#record-#{record.id}-owner", "mail:1")
    assert has_element?(view, "#record-#{record.id}-value", "10 mail.home.example")
    refute has_element?(view, "#record-#{record.id}-menu")

    for event <- ~w(open_edit_record delete_record) do
      render_click(view, event, %{"id" => to_string(record.id)})
      assert has_element?(view, "#flash-error", "home.example is kept in step by mail:1")
      refute has_element?(view, "#record-dialog")
    end

    assert {:ok, _} = Networking.get_dns_record(record.id)
  end

  test "a record that goes with an app names the app", context do
    template = insert(:app_template, name: "Stalwart")
    app = insert(:deployment, app_template: template)
    owner = Networking.deployment_owner(app.id)
    record = insert(:dns_record, dns_zone: context.zone, name: "@", type: "MX", owner: owner)

    {:ok, view, _html} = live(context.conn, ~p"/domains?tab=records")
    assert has_element?(view, "#record-#{record.id}-owner", "Stalwart")

    render_click(view, "delete_record", %{"id" => to_string(record.id)})
    assert has_element?(view, "#flash-error", "home.example is kept in step by Stalwart.")
  end
end
