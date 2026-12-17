defmodule HomelabWeb.DomainsRedesignTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{conn: conn} do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    on_exit(fn -> Application.delete_env(:homelab, :tls_probe_result) end)

    {:ok, conn: conn, tenant: insert(:tenant, name: "Media")}
  end

  describe "page frame" do
    test "opens with the page header and the section switcher, zones selected", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/domains")

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#domains-header h1", "Domains & DNS")
      assert has_element?(view, "#domains-sections[role=tablist]")
      assert has_element?(view, "#tab-zones[aria-selected=true]")
      assert has_element?(view, "#tab-domains[aria-selected=false]")
      assert has_element?(view, "#tab-records[aria-selected=false]")
    end

    test "the switcher selects the tab it patched to", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")

      html = view |> element("#tab-records") |> render_click()

      assert DaisyClasses.find(html) == []
      assert_patch(view, ~p"/domains?tab=records")
      assert has_element?(view, "#tab-records[aria-selected=true]")
      assert has_element?(view, "#tab-zones[aria-selected=false]")
    end
  end

  describe "zones tab" do
    test "empty: no table, an empty state, and both header actions", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/domains")

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#zones-empty")
      refute has_element?(view, "#zones-table")
      assert text_of(view, "#zones-count") == "0 zones"
      assert has_element?(view, "#sync-registrar:not([disabled])", "Sync from registrar")
      assert has_element?(view, "#add-zone.hl-btn-primary", "Add zone")
    end

    test "lists each zone in a table well with its provider, record count and sync state",
         %{conn: conn} do
      zone =
        insert(:dns_zone, name: "kregel.example", provider: "cloudflare", sync_status: :synced)

      insert(:dns_record, dns_zone: zone)
      insert(:dns_record, dns_zone: zone)

      {:ok, view, html} = live(conn, ~p"/domains")

      assert DaisyClasses.find(html) == []
      assert has_element?(view, ".hl-table-well tbody#zones-table > tr#zone-#{zone.id}")
      assert text_of(view, "#zone-#{zone.id} td:nth-child(1)") == "kregel.example"
      assert text_of(view, "#zone-#{zone.id} td:nth-child(2)") == "Cloudflare"
      assert text_of(view, "#zone-#{zone.id} td:nth-child(3)") == "2"
      assert has_element?(view, "#zone-#{zone.id} .hl-pill.hl-success", "Synced")
      refute has_element?(view, "#zones-empty")
    end

    test "edit and delete sit in the row's menu, delete last and confirmed", %{conn: conn} do
      zone = insert(:dns_zone, name: "menu.example")

      {:ok, view, _html} = live(conn, ~p"/domains")

      assert has_element?(view, "#zone-#{zone.id}-menu-button")
      assert has_element?(view, "#zone-#{zone.id}-edit[phx-value-id='#{zone.id}']")

      assert has_element?(
               view,
               "#zone-#{zone.id}-menu hr + #zone-#{zone.id}-delete[data-danger][data-confirm]"
             )
    end

    test "Edit zone opens the zone dialog on that zone", %{conn: conn} do
      zone = insert(:dns_zone, name: "edit.example", provider: "cloudflare")

      {:ok, view, _html} = live(conn, ~p"/domains")
      html = view |> element("#zone-#{zone.id}-edit") |> render_click()

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#zone-dialog #add-zone-form")
      assert has_element?(view, "#zone-dialog-title", "Edit DNS zone")
      assert has_element?(view, "#add-zone-form input[name='zone[name]'][disabled]")
      assert has_element?(view, "#zone-name-locked")

      assert has_element?(
               view,
               "#add-zone-form select[name='zone[provider]'] option[value=cloudflare][selected]"
             )

      assert has_element?(view, "#add-zone-form-save[type=submit][form=add-zone-form]")
    end

    test "Delete zone in the menu deletes the zone", %{conn: conn} do
      zone = insert(:dns_zone, name: "gone.example")

      {:ok, view, _html} = live(conn, ~p"/domains")
      html = view |> element("#zone-#{zone.id}-delete") |> render_click()

      assert DaisyClasses.find(html) == []
      refute has_element?(view, "#zone-#{zone.id}")
      assert has_element?(view, "#flash-info", "Zone deleted.")
      assert Homelab.Repo.get(Homelab.Networking.DnsZone, zone.id) == nil
    end

    test "Add zone opens an empty zone dialog and Cancel closes it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/domains")

      html = view |> element("#add-zone") |> render_click()

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#zone-dialog-title", "Add DNS zone")
      refute has_element?(view, "#add-zone-form input[name='zone[name]'][disabled]")
      refute has_element?(view, "#zone-name-locked")

      view |> element("#add-zone-form-cancel") |> render_click()
      refute has_element?(view, "#zone-dialog")
    end

    test "loading: Sync from registrar is disabled and says so until the sync finishes",
         %{conn: conn} do
      stub(Homelab.Mocks.RegistrarProvider, :list_domains, fn -> {:ok, []} end)

      {:ok, view, _html} = live(conn, ~p"/domains")
      html = view |> element("#sync-registrar") |> render_click()

      assert DaisyClasses.find(html) == []
      syncing = html |> LazyHTML.from_fragment() |> LazyHTML.query("#sync-registrar[disabled]")
      assert syncing |> LazyHTML.text() |> String.trim() == "Syncing…"

      _ = :sys.get_state(view.pid)
      assert has_element?(view, "#sync-registrar:not([disabled])", "Sync from registrar")
      assert has_element?(view, "#flash-info", "Registrar sync complete!")
    end

    test "error: a failed sync is reported and the button comes back", %{conn: conn} do
      stub(Homelab.Mocks.RegistrarProvider, :list_domains, fn ->
        {:error, :no_registrar_configured}
      end)

      {:ok, view, _html} = live(conn, ~p"/domains")
      view |> element("#sync-registrar") |> render_click()
      _ = :sys.get_state(view.pid)

      html = render(view)
      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#flash-error", "No registrar configured")
      assert has_element?(view, "#sync-registrar:not([disabled])")
    end
  end

  describe "domains tab" do
    test "empty: an empty state, a count of 0, and no Re-check TLS", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/domains?tab=domains")

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#domains-empty")
      refute has_element?(view, "#domains-table")
      assert text_of(view, "#domains-count") == "0 domains"
      refute has_element?(view, "#recheck-tls")
      refute has_element?(view, "#domains-valid")
      assert has_element?(view, "#add-domain.hl-btn-primary", "Add domain")
    end

    test "one row per domain with app and space, zone, TLS and exposure", %{
      conn: conn,
      tenant: tenant
    } do
      zone = insert(:dns_zone, name: "kregel.example")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      insert(:domain,
        fqdn: "plex.kregel.example",
        deployment: deployment(tenant, "plex", "plex.kregel.example"),
        dns_zone: zone,
        exposure_mode: :private,
        tls_observed_status: :valid,
        tls_matched_name: "*.kregel.example",
        tls_expires_at: DateTime.add(now, 57, :day),
        tls_checked_at: DateTime.add(now, -2, :hour)
      )

      {:ok, view, html} = live(conn, ~p"/domains?tab=domains")

      assert DaisyClasses.find(html) == []
      row = "#domain-plex-kregel-example"
      assert has_element?(view, ".hl-table-well tbody#domains-table > tr" <> row)
      assert text_of(view, row <> " td:nth-child(1)") == "plex.kregel.example"
      assert text_of(view, row <> " td:nth-child(2)") == "plex Media"
      assert has_element?(view, row <> " td:nth-child(2) .hl-subtle", "Media")
      assert text_of(view, row <> " td:nth-child(3)") == "kregel.example"
      assert has_element?(view, row <> " [data-tls-status=valid].hl-pill.hl-success", "Valid")
      assert has_element?(view, row <> " td:nth-child(4) .hl-mono", "*.kregel.example")
      assert has_element?(view, row <> " td:nth-child(4)", "Checked 2h ago")
      assert text_of(view, row <> " td:nth-child(5)") == "LAN only"
      assert has_element?(view, row <> " td:nth-child(5) .hl-pill:not(.hl-warning)")
    end

    test "the header counts domains and their TLS states", %{conn: conn, tenant: tenant} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      for {name, status} <- [
            {"a", :valid},
            {"b", :valid},
            {"c", :expiring},
            {"d", :self_signed},
            {"e", :unreachable}
          ] do
        insert(:domain,
          fqdn: "#{name}.example",
          deployment: deployment(tenant, name, "#{name}.example"),
          tls_observed_status: status,
          tls_checked_at: now
        )
      end

      insert(:domain,
        fqdn: "f.example",
        deployment: deployment(tenant, "f", "f.example")
      )

      {:ok, view, html} = live(conn, ~p"/domains?tab=domains")

      assert DaisyClasses.find(html) == []
      assert text_of(view, "#domains-count") == "6 domains"
      assert text_of(view, "#domains-valid") == "2 valid"
      assert has_element?(view, "#domains-valid.hl-ink-success")
      assert text_of(view, "#domains-expiring") == "1 expiring"
      assert has_element?(view, "#domains-expiring.hl-ink-warning")
      assert text_of(view, "#domains-failing") == "2 failing"
      assert has_element?(view, "#domains-failing.hl-ink-error")
    end

    test "each failing state says why, in an error pill", %{conn: conn, tenant: tenant} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      cases = [
        {"selfsigned", %{tls_observed_status: :self_signed}, "Default cert", "ACME never issued"},
        {"unreachable", %{tls_observed_status: :unreachable}, "No handshake",
         "Nothing answering on :443"},
        {"mismatch", %{tls_observed_status: :name_mismatch}, "Wrong name",
         "Certificate is for another name"},
        {"expired", %{tls_observed_status: :expired, tls_expires_at: DateTime.add(now, -3, :day)},
         "Expired", "Expired 3d ago"}
      ]

      for {name, attrs, _pill, _detail} <- cases do
        insert(
          :domain,
          Map.merge(
            %{
              fqdn: "#{name}.example",
              deployment: deployment(tenant, name, "#{name}.example"),
              tls_checked_at: now
            },
            attrs
          )
        )
      end

      {:ok, view, html} = live(conn, ~p"/domains?tab=domains")
      assert DaisyClasses.find(html) == []

      for {name, _attrs, pill, detail} <- cases do
        row = "#domain-#{name}-example td:nth-child(4)"
        assert has_element?(view, row <> " .hl-pill.hl-error", pill)
        assert has_element?(view, row <> " div.hl-subtle", detail)
      end
    end

    test "a domain with no zone reads Unlinked and its TLS Untracked", %{
      conn: conn,
      tenant: tenant
    } do
      deployment(tenant, "sabnzbd", "sabnzbd.example")

      {:ok, view, html} = live(conn, ~p"/domains?tab=domains")

      assert DaisyClasses.find(html) == []
      row = "#domain-sabnzbd-example"
      assert has_element?(view, row <> " td:nth-child(3) .text-ink-faint", "Unlinked")
      assert has_element?(view, row <> " [data-tls-status=untracked]", "Untracked")

      assert has_element?(
               view,
               row <> " td:nth-child(4)",
               "No domain record. Redeploy to create one."
             )
    end

    test "public reads Public in warning and SSO in success", %{conn: conn, tenant: tenant} do
      insert(:domain,
        fqdn: "git.example",
        deployment: deployment(tenant, "gitea", "git.example"),
        exposure_mode: :public
      )

      insert(:domain,
        fqdn: "grafana.example",
        deployment: deployment(tenant, "grafana", "grafana.example"),
        exposure_mode: :sso_protected
      )

      {:ok, view, html} = live(conn, ~p"/domains?tab=domains")

      assert DaisyClasses.find(html) == []

      assert has_element?(
               view,
               "#domain-git-example td:nth-child(5) .hl-pill.hl-warning",
               "Public"
             )

      assert has_element?(
               view,
               "#domain-grafana-example td:nth-child(5) .hl-pill.hl-success",
               "SSO"
             )
    end

    test "loading: Re-check TLS is disabled while the check runs", %{conn: conn, tenant: tenant} do
      Application.put_env(:homelab, :tls_probe_result, :healthy)

      insert(:domain,
        fqdn: "probe.example",
        deployment: deployment(tenant, "probe", "probe.example")
      )

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
      html = view |> element("#recheck-tls") |> render_click()

      assert DaisyClasses.find(html) == []
      checking = html |> LazyHTML.from_fragment() |> LazyHTML.query("#recheck-tls[disabled]")
      assert checking |> LazyHTML.text() |> String.trim() == "Checking…"

      for pid <- Task.Supervisor.children(Homelab.TlsProbeSupervisor) do
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
      end

      _ = :sys.get_state(view.pid)
      assert has_element?(view, "#recheck-tls:not([disabled])", "Re-check TLS")
      assert has_element?(view, "#domain-probe-example [data-tls-status=valid]")
    end

    test "Add domain opens the domain dialog with the deployments that have none", %{
      conn: conn,
      tenant: tenant
    } do
      template = insert(:app_template, name: "lidarr")
      free = insert(:deployment, tenant: tenant, app_template: template, domain: nil)
      zone = insert(:dns_zone, name: "pick.example")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=domains")
      html = view |> element("#add-domain") |> render_click()

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#domain-dialog #add-domain-form")

      assert has_element?(
               view,
               "#add-domain-form select[name='add_domain[deployment_id]'] option[value='#{free.id}']",
               "lidarr (Media)"
             )

      assert has_element?(
               view,
               "#add-domain-form select[name='add_domain[dns_zone_id]'] option[value='#{zone.id}']",
               "pick.example"
             )

      assert has_element?(view, "#add-domain-form-save[form=add-domain-form]")
    end
  end

  describe "records tab" do
    test "empty: an empty state and Add record", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/domains?tab=records")

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#records-empty")
      refute has_element?(view, "#records-table")
      assert text_of(view, "#records-count") == "0 records"
      assert has_element?(view, "#add-record.hl-btn-primary", "Add record")
    end

    test "one row per record with type, value, zone, scope and who manages it", %{conn: conn} do
      zone = insert(:dns_zone, name: "rec.example")

      record =
        insert(:dns_record,
          dns_zone: zone,
          name: "www",
          type: "CNAME",
          value: "edge.example.net",
          scope: :internal,
          managed: false
        )

      {:ok, view, html} = live(conn, ~p"/domains?tab=records")

      assert DaisyClasses.find(html) == []
      row = "#record-#{record.id}"
      assert has_element?(view, ".hl-table-well tbody#records-table > tr" <> row)
      assert text_of(view, row <> " td:nth-child(1)") == "www"
      assert has_element?(view, row <> " td:nth-child(2) .hl-tag", "CNAME")
      assert text_of(view, row <> " td:nth-child(3)") == "edge.example.net"
      assert text_of(view, row <> " td:nth-child(4)") == "rec.example"
      assert text_of(view, row <> " td:nth-child(5)") == "Internal"
      assert text_of(view, "#record-#{record.id}-managed") == "Manual"
      refute has_element?(view, "#record-#{record.id}-unpublished")
    end

    test "error: a record that failed to publish says so with the provider's reason", %{
      conn: conn
    } do
      zone = insert(:dns_zone, name: "fail.example")

      record =
        insert(:dns_record, dns_zone: zone, name: "doomed", last_sync_error: "403 bad token")

      {:ok, view, html} = live(conn, ~p"/domains?tab=records")

      assert DaisyClasses.find(html) == []

      assert has_element?(
               view,
               "#record-#{record.id}-unpublished.hl-ink-error[title='403 bad token']",
               "Not published"
             )

      assert text_of(view, "#record-#{record.id}-managed") == "Auto"
    end

    test "Edit record opens the record dialog with its own values selected", %{conn: conn} do
      zone = insert(:dns_zone, name: "edit.example")

      record =
        insert(:dns_record, dns_zone: zone, name: "mx", type: "MX", scope: :both, ttl: 600)

      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")
      html = view |> element("#record-#{record.id}-edit") |> render_click()

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#record-dialog #add-record-form")

      assert has_element?(
               view,
               "#add-record-form select[name='record[dns_zone_id]'] option[value='#{zone.id}'][selected]"
             )

      assert has_element?(
               view,
               "#add-record-form select[name='record[type]'] option[value=MX][selected]"
             )

      assert has_element?(
               view,
               "#add-record-form select[name='record[scope]'] option[value=both][selected]"
             )

      assert has_element?(view, "#add-record-form input[name='record[ttl]'][value='600']")
    end

    test "Delete record in the menu deletes the record", %{conn: conn} do
      zone = insert(:dns_zone, name: "del.example")
      record = insert(:dns_record, dns_zone: zone, name: "old")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")

      assert has_element?(
               view,
               "#record-#{record.id}-menu hr + #record-#{record.id}-delete[data-danger][data-confirm]"
             )

      html = view |> element("#record-#{record.id}-delete") |> render_click()

      assert DaisyClasses.find(html) == []
      refute has_element?(view, "#record-#{record.id}")
      assert has_element?(view, "#flash-info", "DNS record deleted.")
    end

    test "Add record opens the record dialog", %{conn: conn} do
      insert(:dns_zone, name: "new.example")

      {:ok, view, _html} = live(conn, ~p"/domains?tab=records")
      html = view |> element("#add-record") |> render_click()

      assert DaisyClasses.find(html) == []
      assert has_element?(view, "#record-dialog-title", "Add DNS record")
      assert has_element?(view, "#add-record-form-save[form=add-record-form]")
    end
  end

  defp deployment(tenant, app_name, domain) do
    insert(:deployment,
      tenant: tenant,
      app_template: insert(:app_template, name: app_name, exposure_mode: :private),
      status: :running,
      domain: domain
    )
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
end
