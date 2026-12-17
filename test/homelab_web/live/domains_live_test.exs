defmodule HomelabWeb.DomainsLiveTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  setup :set_mox_global
  setup :verify_on_exit!

  # Row ids are the fqdn with dots swapped for dashes, so a selector can name one row.
  @wildcarded "#domain-grafana-tls-example-com "

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    :ok
  end

  setup %{conn: conn} do
    tenant = insert(:tenant)
    template = insert(:app_template)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    {:ok, conn: conn, tenant: tenant, template: template}
  end

  describe "mount" do
    test "renders domains page with zones tab", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/domains")
      assert html =~ "Domains &amp; DNS" or html =~ "Domains"
      assert html =~ "DNS Zones"
    end

    test "shows tab navigation", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      assert has_element?(view, "button", "DNS Zones")
      assert has_element?(view, "button", "Domains")
      assert has_element?(view, "button", "DNS Records")
    end

    test "shows empty zones state", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/domains")
      assert html =~ "No DNS zones" or html =~ "0 zone(s)"
    end
  end

  describe "tab switching" do
    test "switch to domains tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "domains"})
      assert html =~ "Domains" or html =~ "domain(s)"
    end

    test "switch to records tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "records"})
      assert html =~ "DNS Records" or html =~ "record(s)"
    end

    test "switch back to zones tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      render_click(view, "switch_tab", %{"tab" => "zones"})
      assert text_of(view, "#zones-count") == "0 zones"
    end
  end

  describe "zone CRUD" do
    test "open_add_zone shows modal", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "open_add_zone", %{})
      assert has_element?(view, "#add-zone-form")
    end

    test "close_modal hides add zone modal", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "open_add_zone", %{})
      assert has_element?(view, "#add-zone-form")
      render_click(view, "close_modal", %{})
      refute has_element?(view, "#add-zone-form")
    end

    test "save_zone creates a new DNS zone", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "open_add_zone", %{})

      html =
        view
        |> form("#add-zone-form", %{"zone" => %{"name" => "example.com"}})
        |> render_submit()

      assert html =~ "Zone created successfully" or html =~ "example.com"
    end

    test "delete_zone deletes a zone", %{conn: conn} do
      zone = insert(:dns_zone, name: "deleteme.com")
      {:ok, view, _html} = live(conn, ~p"/domains")

      html = render_click(view, "delete_zone", %{"id" => to_string(zone.id)})
      assert html =~ "Zone deleted"
    end

    # Moving a zone from manual to cloudflare used to mean deleting it and cascading
    # away every record it held, for what is only a change of who answers for it.
    test "a zone's provider is editable in place", %{conn: conn} do
      zone =
        insert(:dns_zone,
          name: "movable.example.com",
          provider: "manual",
          sync_status: :synced
        )

      insert(:dns_record, dns_zone: zone, name: "keep", value: "10.0.0.1")

      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "open_edit_zone", %{"id" => to_string(zone.id)})

      view
      |> form("#add-zone-form", %{
        "zone" => %{"provider" => "cloudflare", "provider_zone_id" => "cf-123"}
      })
      |> render_submit()

      updated = Homelab.Networking.get_dns_zone!(zone.id)
      assert updated.provider == "cloudflare"
      assert updated.provider_zone_id == "cf-123"
      assert updated.name == "movable.example.com"

      # What the old provider had published says nothing about the new one.
      assert updated.sync_status == :pending

      # And the records the delete-and-recreate dance used to destroy are still here.
      assert length(Homelab.Networking.list_dns_records_for_zone(zone.id)) == 1
    end

    test "a zone's name is not editable, since its records hang off it", %{conn: conn} do
      zone = insert(:dns_zone, name: "fixed.example.com", provider: "manual")

      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "open_edit_zone", %{"id" => to_string(zone.id)})

      # Posted directly rather than through the form: the input is disabled client-side,
      # but the server is what has to refuse it.
      render_submit(view, "save_zone", %{
        "zone" => %{"name" => "renamed.example.com", "provider" => "manual"}
      })

      assert Homelab.Networking.get_dns_zone!(zone.id).name == "fixed.example.com"
    end
  end

  describe "with existing zones" do
    setup do
      zone = insert(:dns_zone, name: "test.example.com")
      {:ok, zone: zone}
    end

    test "shows zone in table", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/domains")
      assert html =~ "test.example.com"
    end

    test "shows zone count", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      assert text_of(view, "#zones-count") == "1 zone"
    end
  end

  describe "domain assignment" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "ext_1",
          domain: nil
        )

      zone = insert(:dns_zone, name: "myzone.com")
      {:ok, deployment: deployment, zone: zone}
    end

    test "open_add_domain shows modal", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "domains"})
      render_click(view, "open_add_domain", %{})
      assert has_element?(view, "#add-domain-form")
    end

    test "save_domain assigns domain to deployment", %{
      conn: conn,
      deployment: dep,
      zone: zone
    } do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "domains"})
      render_click(view, "open_add_domain", %{})

      html =
        view
        |> form("#add-domain-form", %{
          "add_domain" => %{
            "deployment_id" => to_string(dep.id),
            "domain" => "app.myzone.com",
            "dns_zone_id" => to_string(zone.id)
          }
        })
        |> render_submit()

      assert html =~ "Domain assigned successfully"
    end
  end

  describe "DNS record CRUD" do
    setup do
      zone = insert(:dns_zone, name: "records.example.com")
      {:ok, zone: zone}
    end

    test "open_add_record shows modal", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      render_click(view, "open_add_record", %{})
      assert has_element?(view, "#add-record-form")
    end

    test "save_record creates a DNS record", %{conn: conn, zone: zone} do
      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone_id, _attrs -> {:ok, %{id: "rec_1"}} end)

      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      render_click(view, "open_add_record", %{})

      html =
        view
        |> form("#add-record-form", %{
          "record" => %{
            "dns_zone_id" => to_string(zone.id),
            "name" => "www",
            "type" => "A",
            "value" => "192.168.1.100",
            "ttl" => "300",
            "scope" => "public"
          }
        })
        |> render_submit()

      assert html =~ "DNS record created"
    end

    test "open_edit_record then save_record updates the record", %{conn: conn, zone: zone} do
      record =
        insert(:dns_record, dns_zone: zone, name: "edit-me", type: "A", value: "10.0.0.1")

      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _attrs -> {:ok, %{id: "rec_x"}} end)
      |> stub(:update_record, fn _zone, _id, _attrs -> {:ok, %{id: "rec_x"}} end)

      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      render_click(view, "open_edit_record", %{"id" => to_string(record.id)})

      html =
        view
        |> form("#add-record-form", %{
          "record" => %{
            "dns_zone_id" => to_string(zone.id),
            "name" => "edit-me",
            "type" => "A",
            "value" => "10.0.0.2",
            "ttl" => "600",
            "scope" => "public"
          }
        })
        |> render_submit()

      assert html =~ "DNS record updated"
      assert {:ok, updated} = Homelab.Networking.get_dns_record(record.id)
      assert updated.value == "10.0.0.2"
      assert updated.ttl == 600
    end

    # This form's three selects were raw `<select>`s with no `selected=`, so `@modal_form`
    # never reached them and the browser picked the first option. Opening a CNAME to
    # change its TTL submitted type=A and scope=public — and the change was then PUSHED
    # to the provider, overwriting its copy.
    #
    # The test above could not see it: it supplies type and scope by hand on a record
    # that is already A/public. These render the form and read back what it would post.
    test "editing a CNAME renders it selected, so a save cannot silently make it an A", %{
      conn: conn,
      zone: zone
    } do
      record =
        insert(:dns_record,
          dns_zone: zone,
          name: "www",
          type: "CNAME",
          value: "example.com",
          scope: :internal,
          managed: false
        )

      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      render_click(view, "open_edit_record", %{"id" => to_string(record.id)})

      assert has_element?(
               view,
               ~s(select[name="record[type]"] option[value="CNAME"][selected])
             ),
             "the record's own type must be pre-selected, or the browser posts the first option"

      assert has_element?(
               view,
               ~s(select[name="record[scope]"] option[value="internal"][selected])
             ),
             "an internal record must not silently become public on edit"

      assert has_element?(
               view,
               ~s(select[name="record[dns_zone_id]"] option[value="#{zone.id}"][selected])
             )

      # And the A option must NOT be the selected one, which is what the browser would
      # otherwise post.
      refute has_element?(view, ~s(select[name="record[type]"] option[value="A"][selected]))
    end

    # Every provider failure was swallowed into `:ok` by three `-> :ok` discards, and the
    # flash always said success — a record that resolved nowhere looked identical to one
    # serving traffic, with no field that could say otherwise.
    test "a provider failure is reported and recorded on the row", %{conn: conn, zone: zone} do
      Homelab.Mocks.DnsProvider
      |> stub(:list_records, fn _zone -> {:ok, []} end)
      |> stub(:create_record, fn _zone, _attrs -> {:error, {:api_error, 403, "bad token"}} end)

      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      render_click(view, "open_add_record", %{})

      html =
        view
        |> form("#add-record-form", %{
          "record" => %{
            "dns_zone_id" => to_string(zone.id),
            "name" => "doomed",
            "type" => "A",
            "value" => "10.0.0.9",
            "ttl" => "300",
            "scope" => "public"
          }
        })
        |> render_submit()

      assert html =~ "could not be published"

      record = Homelab.Repo.get_by!(Homelab.Networking.DnsRecord, name: "doomed")
      assert record.last_sync_error =~ "403"
      assert record.last_synced_at == nil

      # ...and it stays visible after the flash is gone.
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "records"})
      assert html =~ "Not published"
    end

    test "a successful push records when it synced", %{conn: conn, zone: zone} do
      Homelab.Mocks.DnsProvider
      |> stub(:list_records, fn _zone -> {:ok, []} end)
      |> stub(:create_record, fn _zone, _attrs -> {:ok, %{id: "rec_ok"}} end)

      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      render_click(view, "open_add_record", %{})

      html =
        view
        |> form("#add-record-form", %{
          "record" => %{
            "dns_zone_id" => to_string(zone.id),
            "name" => "fine",
            "type" => "A",
            "value" => "10.0.0.10",
            "ttl" => "300",
            "scope" => "public"
          }
        })
        |> render_submit()

      assert html =~ "published"

      record = Homelab.Repo.get_by!(Homelab.Networking.DnsRecord, name: "fine")
      assert record.last_sync_error == nil
      assert record.last_synced_at != nil
    end

    test "delete_record deletes a DNS record", %{conn: conn, zone: zone} do
      record = insert(:dns_record, dns_zone: zone, name: "todelete", value: "10.0.0.1")

      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})

      html = render_click(view, "delete_record", %{"id" => to_string(record.id)})
      assert html =~ "DNS record deleted"
    end
  end

  describe "sync_registrar" do
    test "triggers registrar sync", %{conn: conn} do
      Homelab.Mocks.RegistrarProvider
      |> stub(:list_domains, fn -> {:ok, []} end)

      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "sync_registrar", %{})
      _ = :sys.get_state(view.pid)
      html = render(view)
      assert html =~ "Sync" or html =~ "sync" or html =~ "registrar"
    end
  end

  describe "handle_info :do_sync_registrar" do
    test "syncs domains from registrar", %{conn: conn} do
      Homelab.Mocks.RegistrarProvider
      |> expect(:list_domains, fn -> {:ok, []} end)

      {:ok, view, _html} = live(conn, ~p"/domains")
      ref = Process.monitor(view.pid)
      send(view.pid, :do_sync_registrar)
      # The sync runs inside the page's `handle_info`, so this returns once it is done.
      _ = :sys.get_state(view.pid)
      refute_received {:DOWN, ^ref, :process, _, _}
      html = render(view)
      assert html =~ "Sync" or html =~ "zone" or html =~ "domain"
    end
  end

  describe "records tab with existing records" do
    setup do
      zone = insert(:dns_zone, name: "reczone.example.com")

      record_a =
        insert(:dns_record,
          dns_zone: zone,
          name: "www",
          type: "A",
          value: "10.0.0.1",
          scope: :public,
          managed: false
        )

      record_cname =
        insert(:dns_record,
          dns_zone: zone,
          name: "mail",
          type: "CNAME",
          value: "mail.provider.com",
          scope: :internal,
          managed: true
        )

      {:ok, zone: zone, record_a: record_a, record_cname: record_cname}
    end

    test "renders records table with record data", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "records"})
      assert html =~ "www"
      assert html =~ "10.0.0.1"
      assert html =~ "reczone.example.com"
    end

    test "shows record type badges", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "records"})
      assert html =~ "A"
      assert html =~ "CNAME"
    end

    test "shows managed vs manual labels", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "records"})
      assert html =~ "Auto"
      assert html =~ "Manual"
    end

    test "shows correct record count", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      assert text_of(view, "#records-count") == "2 records"
    end

    test "delete button present for each record", %{conn: conn, record_a: record} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      assert has_element?(view, "#record-#{record.id}-delete[phx-value-id='#{record.id}']")
    end
  end

  describe "domains tab with existing domain assignments" do
    setup %{tenant: tenant, template: template} do
      zone = insert(:dns_zone, name: "assigned.example.com")

      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "ext_domain",
          domain: "app.assigned.example.com"
        )

      domain =
        insert(:domain,
          fqdn: "app.assigned.example.com",
          deployment: deployment,
          dns_zone: zone,
          tls_status: :active,
          exposure_mode: :public,
          tls_observed_status: :valid,
          tls_matched_name: "app.assigned.example.com",
          tls_checked_at: DateTime.utc_now() |> DateTime.truncate(:second)
        )

      {:ok, deployment: deployment, domain: domain, zone: zone}
    end

    test "shows domain in domains table", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "domains"})
      assert html =~ "app.assigned.example.com"
    end

    test "shows TLS status badge", %{conn: conn} do
      view = mounted_on_domains_tab(conn)
      assert has_element?(view, "#domain-app-assigned-example-com [data-tls-status='valid']")
    end

    test "shows domain count", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "domains"})
      assert text_of(view, "#domains-count") == "1 domain"
    end

    test "shows zone name for linked domain", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "domains"})
      assert html =~ "assigned.example.com"
    end
  end

  describe "save_domain with invalid deployment" do
    test "shows error for non-existent deployment", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "domains"})
      render_click(view, "open_add_domain", %{})

      html =
        render_click(view, "save_domain", %{
          "add_domain" => %{
            "deployment_id" => "999999",
            "domain" => "bad.example.com",
            "dns_zone_id" => ""
          }
        })

      assert html =~ "not found" or html =~ "error" or html =~ "Error" or html =~ "Failed"
    end
  end

  describe "save_domain without dns zone" do
    setup %{tenant: tenant, template: template} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "ext_nozone",
          domain: nil
        )

      {:ok, deployment: deployment}
    end

    test "assigns domain without creating dns entry", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "domains"})
      render_click(view, "open_add_domain", %{})

      html =
        view
        |> form("#add-domain-form", %{
          "add_domain" => %{
            "deployment_id" => to_string(dep.id),
            "domain" => "nozone.example.com",
            "dns_zone_id" => ""
          }
        })
        |> render_submit()

      assert html =~ "Domain assigned successfully"
    end
  end

  describe "zone with records count" do
    setup do
      zone = insert(:dns_zone, name: "counted.example.com")
      insert(:dns_record, dns_zone: zone, name: "a1", value: "10.0.0.1")
      insert(:dns_record, dns_zone: zone, name: "a2", value: "10.0.0.2")
      insert(:dns_record, dns_zone: zone, name: "a3", value: "10.0.0.3")
      {:ok, zone: zone}
    end

    test "shows zone with record count in table", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/domains")
      assert html =~ "counted.example.com"
      assert html =~ "3"
    end
  end

  describe "sync_registrar error handling" do
    test "shows error when no registrar configured", %{conn: conn} do
      Homelab.Mocks.RegistrarProvider
      |> stub(:list_domains, fn -> {:error, :no_registrar_configured} end)

      {:ok, view, _html} = live(conn, ~p"/domains")
      send(view.pid, :do_sync_registrar)
      _ = :sys.get_state(view.pid)
      html = render(view)
      assert html =~ "No registrar configured" or html =~ "Sync" or html =~ "error"
    end
  end

  describe "empty states" do
    test "domains tab shows empty state when no domains", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "domains"})
      assert html =~ "No domains configured" or html =~ "0 domain(s)"
    end

    test "records tab shows empty state when no records", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "records"})
      assert html =~ "No DNS records" or html =~ "0 record(s)"
    end
  end

  describe "add record form" do
    setup do
      zone = insert(:dns_zone, name: "formzone.example.com")
      {:ok, zone: zone}
    end

    test "open_add_record shows form with zone select", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      render_click(view, "open_add_record", %{})
      assert has_element?(view, "#add-record-form")
      html = render(view)
      assert html =~ "formzone.example.com"
    end

    test "close modal hides add record form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      render_click(view, "open_add_record", %{})
      assert has_element?(view, "#add-record-form")
      render_click(view, "close_modal", %{})
      refute has_element?(view, "#add-record-form")
    end
  end

  describe "zones tab with multiple zones" do
    setup do
      zone1 = insert(:dns_zone, name: "alpha.example.com")
      zone2 = insert(:dns_zone, name: "beta.example.com")
      zone3 = insert(:dns_zone, name: "gamma.example.com")
      {:ok, zones: [zone1, zone2, zone3]}
    end

    test "renders all three zones in table", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/domains")
      assert html =~ "alpha.example.com"
      assert html =~ "beta.example.com"
      assert html =~ "gamma.example.com"
    end

    test "shows correct zone count for multiple zones", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      assert text_of(view, "#zones-count") == "3 zones"
    end

    test "each zone has a delete button", %{conn: conn, zones: zones} do
      {:ok, view, _html} = live(conn, ~p"/domains")

      for zone <- zones do
        assert has_element?(view, "#zone-#{zone.id}-delete[phx-value-id='#{zone.id}']")
      end
    end
  end

  describe "records tab with different record types" do
    setup do
      zone = insert(:dns_zone, name: "typezone.example.com")

      record_a =
        insert(:dns_record,
          dns_zone: zone,
          name: "web",
          type: "A",
          value: "10.0.0.10",
          scope: :public,
          managed: false
        )

      record_cname =
        insert(:dns_record,
          dns_zone: zone,
          name: "cdn",
          type: "CNAME",
          value: "cdn.provider.net",
          scope: :public,
          managed: true
        )

      record_txt =
        insert(:dns_record,
          dns_zone: zone,
          name: "_dmarc",
          type: "TXT",
          value: "v=DMARC1; p=none",
          scope: :public,
          managed: false
        )

      {:ok, zone: zone, record_a: record_a, record_cname: record_cname, record_txt: record_txt}
    end

    test "renders A, CNAME, and TXT type badges", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "records"})
      assert html =~ "A"
      assert html =~ "CNAME"
      assert html =~ "TXT"
    end

    test "renders record names for all types", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "records"})
      assert html =~ "web"
      assert html =~ "cdn"
      assert html =~ "_dmarc"
    end

    test "renders record values for all types", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      html = render_click(view, "switch_tab", %{"tab" => "records"})
      assert html =~ "10.0.0.10"
      assert html =~ "cdn.provider.net"
      assert html =~ "v=DMARC1"
    end

    test "shows 3 record count", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")
      render_click(view, "switch_tab", %{"tab" => "records"})
      assert text_of(view, "#records-count") == "3 records"
    end
  end

  # The column used to render `domains.tls_status`, which is written only by CertManager
  # and is never written at all for a deployment whose domain lives as a plain string
  # with no `domains` row -- so a box whose every name had been served by a real
  # wildcard certificate for months reported all of them as "Pending". These cover the
  # cell against the certificate actually being served.
  describe "domains tab TLS column" do
    setup %{tenant: tenant, template: template} do
      zone = insert(:dns_zone, name: "tls.example.com")

      # Stored :pending in the lifecycle column, but OBSERVED as covered by a wildcard.
      # The regression, exactly: the page read the first and reported "Pending".
      wildcarded =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "ext_tls_wildcard",
          domain: "grafana.tls.example.com"
        )

      wildcarded_row =
        insert(:domain,
          fqdn: "grafana.tls.example.com",
          deployment: wildcarded,
          dns_zone: zone,
          tls_status: :pending,
          exposure_mode: :public,
          tls_observed_status: :valid,
          tls_matched_name: "*.tls.example.com",
          tls_issuer: "Let's Encrypt R3",
          tls_expires_at:
            DateTime.utc_now() |> DateTime.add(60, :day) |> DateTime.truncate(:second),
          tls_checked_at: DateTime.utc_now() |> DateTime.truncate(:second)
        )

      # A row nobody has observed yet.
      unobserved_deployment =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "ext_tls_unobserved",
          domain: "fresh.tls.example.com"
        )

      insert(:domain,
        fqdn: "fresh.tls.example.com",
        deployment: unobserved_deployment,
        dns_zone: zone,
        tls_status: :pending,
        exposure_mode: :public
      )

      # No `domains` row at all -- the branch that used to hardcode :pending. There is
      # nowhere to record an observation for this one.
      insert(:deployment,
        tenant: tenant,
        app_template: template,
        status: :running,
        external_id: "ext_tls_untracked",
        domain: "apex.example.org"
      )

      on_exit(fn -> Application.delete_env(:homelab, :tls_probe_result) end)

      {:ok, zone: zone, wildcarded_row: wildcarded_row}
    end

    test "reports the wildcard certificate a subdomain is served by", %{conn: conn} do
      html = render(mounted_on_domains_tab(conn))

      assert html =~ "*.tls.example.com"

      assert has_element?(
               mounted_on_domains_tab(conn),
               @wildcarded <> "[data-tls-status='valid']"
             )
    end

    test "says how old the reading is", %{conn: conn} do
      assert render(mounted_on_domains_tab(conn)) =~ "Checked just now"
    end

    # A stored status with no age cannot be acted on, and "we have not looked" is not
    # the same claim as any certificate state.
    test "distinguishes a row nobody has observed from an unhealthy one", %{conn: conn} do
      view = mounted_on_domains_tab(conn)

      assert has_element?(view, "#domain-fresh-tls-example-com [data-tls-status='never_checked']")
      refute render(view) =~ "checked just now · fresh"
    end

    test "says plainly that a deployment with no domains row is untracked", %{conn: conn} do
      view = mounted_on_domains_tab(conn)

      assert has_element?(view, "#domain-apex-example-org [data-tls-status='untracked']")
      assert render(view) =~ "No domain record"
    end

    # The point of storing it. A page view is a read, and 19 rows must not become 19
    # handshakes every time someone opens the tab.
    test "does not probe on render", %{conn: conn} do
      # If the page probed, it would pick this up and report self-signed instead of the
      # :valid the row records.
      Application.put_env(:homelab, :tls_probe_result, :self_signed)

      view = mounted_on_domains_tab(conn)

      assert has_element?(view, @wildcarded <> "[data-tls-status='valid']")
      refute has_element?(view, @wildcarded <> "[data-tls-status='self_signed']")
    end

    test "does not write the lifecycle column while reporting", %{conn: conn, wildcarded_row: row} do
      _view = mounted_on_domains_tab(conn)

      # `tls_status` is written only with a handshake; rendering must not touch it.
      assert Homelab.Repo.get!(Homelab.Networking.Domain, row.id).tls_status == :pending
    end

    test "re-check observes again and records what it finds", %{conn: conn, wildcarded_row: row} do
      Application.put_env(:homelab, :tls_probe_result, :self_signed)

      view = mounted_on_domains_tab(conn)
      assert has_element?(view, @wildcarded <> "[data-tls-status='valid']")

      render_click(view, "recheck_tls", %{})

      await_recheck(view)
      assert has_element?(view, @wildcarded <> "[data-tls-status='self_signed']")

      reloaded = Homelab.Repo.get!(Homelab.Networking.Domain, row.id)
      assert reloaded.tls_observed_status == :self_signed
      # Decided from the same handshake: a pending domain serving the default certificate
      # has never served a valid one, so it stays pending.
      assert reloaded.tls_status == :pending
    end

    test "re-check reaches a row that had never been observed", %{conn: conn} do
      view = mounted_on_domains_tab(conn)
      assert has_element?(view, "#domain-fresh-tls-example-com [data-tls-status='never_checked']")

      render_click(view, "recheck_tls", %{})

      await_recheck(view)
      assert has_element?(view, "#domain-fresh-tls-example-com [data-tls-status='valid']")
    end

    test "shows exposure mode badges", %{conn: conn} do
      html = render(mounted_on_domains_tab(conn))
      assert html =~ "Public" or html =~ "SSO"
    end

    test "shows domain count for multiple domains", %{conn: conn} do
      assert text_of(mounted_on_domains_tab(conn), "#domains-count") == "3 domains"
    end
  end

  defp mounted_on_domains_tab(conn) do
    {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
    view
  end

  defp text_of(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  # The probes run in a task under `Homelab.TlsProbeSupervisor`, so the first render can
  # honestly still read "Checking…". The page learns the result from the task's reply.
  # Once every task under the supervisor is down, that reply is in the page's mailbox,
  # and `:sys.get_state/1` returns once the page has handled it.
  defp await_recheck(view) do
    Homelab.TlsProbeSupervisor
    |> Task.Supervisor.children()
    |> Enum.each(fn task ->
      ref = Process.monitor(task)
      assert_receive {:DOWN, ^ref, :process, ^task, _reason}, 5_000
    end)

    _ = :sys.get_state(view.pid)
    :ok
  end
end
