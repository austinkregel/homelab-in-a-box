defmodule HomelabWeb.DomainsLive do
  use HomelabWeb, :live_view

  alias Homelab.Accounts
  alias Homelab.Tenants
  alias Homelab.Networking
  alias Homelab.Networking.DnsRecord
  alias Homelab.Networking.TlsObserver
  alias Homelab.Deployments
  alias Homelab.Deployments.Access
  alias Homelab.Services.GatewayProvisioner

  @tabs ~w(zones domains records)

  # What a member may do here: read the tabs and re-check the certificates the Domains
  # tab shows. Every other event changes a zone, a domain or a record, or imports zones
  # from the registrar, and is refused to a member however it arrives.
  @member_events ~w(switch_tab recheck_tls)

  @impl true
  def mount(_params, _session, socket) do
    tenants = Tenants.list_active_tenants()

    # The ACME notices read the provisioner's last ensure and the ACME email setting.
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Homelab.PubSub, GatewayProvisioner.topic())
      Homelab.Settings.subscribe()
    end

    socket =
      socket
      |> assign(:page_title, "Domains & DNS")
      # Members can open this page; changing DNS is for administrators, by the predicate
      # the router's RequireAdmin uses.
      |> assign(:admin?, Accounts.admin?(socket.assigns.current_user))
      |> assign(:tenants, tenants)
      |> assign(:active_tab, "zones")
      |> assign(:show_modal, nil)
      |> assign(:modal_form, nil)
      |> assign(:editing_zone_id, nil)
      |> assign(:editing_record_id, nil)
      |> assign(:syncing, false)
      |> assign(:rechecking, false)
      # The monitor of the running TLS re-check, matched against its reply and its `:DOWN`.
      |> assign(:recheck_ref, nil)
      |> load_all_data()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = params["tab"]
    tab = if tab in @tabs, do: tab, else: "zones"
    {:noreply, assign(socket, :active_tab, tab)}
  end

  @impl true
  def handle_event(event, _params, %{assigns: %{admin?: false}} = socket)
      when event not in @member_events do
    {:noreply, put_flash(socket, :error, "Only an administrator can change domains and DNS.")}
  end

  def handle_event("switch_tab", %{"tab" => tab}, socket) when tab in @tabs do
    {:noreply,
     socket
     |> assign(:active_tab, tab)
     |> push_patch(to: ~p"/domains?tab=#{tab}")}
  end

  def handle_event("sync_registrar", _params, socket) do
    socket = assign(socket, :syncing, true)
    send(self(), :do_sync_registrar)
    {:noreply, socket}
  end

  def handle_event("open_add_zone", _params, socket) do
    form = to_form(%{"name" => "", "provider" => "manual"}, as: :zone)
    {:noreply, assign(socket, show_modal: :add_zone, modal_form: form, editing_zone_id: nil)}
  end

  # A zone had no edit path, so changing who answers for it meant deleting the zone and
  # cascading away every record it held.
  def handle_event("open_edit_zone", %{"id" => id}, socket) do
    zone = Networking.get_dns_zone!(String.to_integer(id))

    form =
      to_form(
        %{
          "name" => zone.name,
          "provider" => zone.provider,
          "provider_zone_id" => zone.provider_zone_id || ""
        },
        as: :zone
      )

    {:noreply, assign(socket, show_modal: :add_zone, modal_form: form, editing_zone_id: zone.id)}
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply,
     assign(socket,
       show_modal: nil,
       modal_form: nil,
       editing_zone_id: nil,
       editing_record_id: nil
     )}
  end

  def handle_event("save_zone", %{"zone" => params}, socket) do
    result =
      case socket.assigns[:editing_zone_id] do
        nil -> Networking.create_dns_zone(params)
        id -> Networking.update_dns_zone(Networking.get_dns_zone!(id), params)
      end

    case result do
      {:ok, _zone} ->
        verb = if socket.assigns[:editing_zone_id], do: "updated", else: "created"

        {:noreply,
         socket
         |> load_all_data()
         |> assign(show_modal: nil, modal_form: nil, editing_zone_id: nil)
         |> put_flash(:info, "Zone #{verb} successfully!")}

      {:error, changeset} ->
        {:noreply, assign(socket, modal_form: to_form(changeset, as: :zone))}
    end
  end

  def handle_event("delete_zone", %{"id" => id}, socket) do
    zone = Networking.get_dns_zone!(String.to_integer(id))

    case Networking.delete_dns_zone(zone) do
      {:ok, _} ->
        {:noreply,
         socket
         |> load_all_data()
         |> put_flash(:info, "Zone deleted.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to delete zone.")}
    end
  end

  def handle_event("open_add_domain", _params, socket) do
    form =
      to_form(%{"deployment_id" => "", "domain" => "", "dns_zone_id" => ""},
        as: :add_domain
      )

    {:noreply, assign(socket, show_modal: :add_domain, modal_form: form)}
  end

  def handle_event(
        "save_domain",
        %{"add_domain" => %{"deployment_id" => deployment_id, "domain" => domain} = params},
        socket
      ) do
    deployment_id = String.to_integer(deployment_id)

    case Deployments.get_deployment(deployment_id) do
      {:ok, deployment} ->
        case Deployments.update_deployment(deployment, %{domain: domain}) do
          {:ok, _} ->
            dns_zone_id = params["dns_zone_id"]

            if dns_zone_id && dns_zone_id != "" do
              Networking.create_domain(%{
                fqdn: domain,
                deployment_id: deployment_id,
                dns_zone_id: String.to_integer(dns_zone_id),
                tls_status: :pending
              })
            end

            {:noreply,
             socket
             |> load_all_data()
             |> assign(show_modal: nil, modal_form: nil)
             |> put_flash(:info, "Domain assigned successfully!")}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, "Failed to assign domain.")}
        end

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Deployment not found")}
    end
  end

  def handle_event("open_add_record", _params, socket) do
    form = record_form(%DnsRecord{type: "A"}, %{})
    {:noreply, assign(socket, show_modal: :add_record, modal_form: form, editing_record_id: nil)}
  end

  def handle_event("open_edit_record", %{"id" => id}, socket) do
    case Networking.get_dns_record!(String.to_integer(id)) do
      %DnsRecord{owner: nil} = record ->
        {:noreply,
         assign(socket,
           show_modal: :add_record,
           modal_form: record_form(record, %{}),
           editing_record_id: record.id
         )}

      owned ->
        {:noreply, put_flash(socket, :error, owned_message(owned))}
    end
  end

  def handle_event("validate_record", %{"record" => params}, socket) do
    form = socket |> edited_record() |> record_form(params, action: :validate)
    {:noreply, assign(socket, :modal_form, form)}
  end

  def handle_event("save_record", %{"record" => params}, socket) do
    attrs = record_attrs(params)

    result =
      case socket.assigns.editing_record_id do
        nil -> Networking.create_dns_record(Map.put(attrs, "managed", false))
        _id -> Networking.update_dns_record(edited_record(socket), attrs)
      end

    case result do
      {:ok, record} ->
        verb = if socket.assigns.editing_record_id, do: "updated", else: "created"

        # The push result used to be discarded and the flash always said success, so an
        # expired token or an unconfigured provider produced a record that resolved
        # nowhere and reported as done. The row now carries the failure too, so it
        # survives the reload rather than living only in a flash.
        #
        # Push BEFORE reloading, or the table would render the row's sync state from
        # before the attempt and the badge would lag by one save.
        push_result = Networking.push_record_to_provider(record)

        socket =
          socket
          |> load_all_data()
          |> assign(show_modal: nil, modal_form: nil, editing_record_id: nil)

        case push_result do
          :ok ->
            {:noreply, put_flash(socket, :info, "DNS record #{verb} and published.")}

          {:error, message} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "DNS record #{verb}, but it could not be published — #{message}"
             )}
        end

      {:error, changeset} ->
        {:noreply, assign(socket, modal_form: to_form(changeset, as: :record))}
    end
  end

  def handle_event("delete_record", %{"id" => id}, socket) do
    case Networking.get_dns_record!(String.to_integer(id)) do
      %DnsRecord{owner: nil} = record ->
        case Networking.delete_dns_record(record) do
          {:ok, _} ->
            {:noreply,
             socket
             |> load_all_data()
             |> put_flash(:info, "DNS record deleted.")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to delete record.")}
        end

      owned ->
        {:noreply, put_flash(socket, :error, owned_message(owned))}
    end
  end

  # For the operator who just fixed DNS or watched ACME finish and does not want to wait
  # up to six hours for `CertManager`'s next pass to notice.
  #
  # This is the ONLY thing on this page that opens a handshake, and it takes an explicit
  # click to do it. Ordinary page views read the rows the observer wrote — a table of 19
  # domains that probed on render would put 19 TLS connections on the box every time
  # someone glanced at the tab.
  def handle_event("recheck_tls", _params, socket) do
    fqdns = Enum.map(socket.assigns.domains, & &1.domain)

    # Off-process: 19 handshakes against hosts that may not answer, and the page must
    # not sit on their timeouts. async_nolink, so the page is told when the check ends
    # either way: its result as `{ref, result}`, a crash as `:DOWN`.
    task =
      Task.Supervisor.async_nolink(Homelab.TlsProbeSupervisor, fn ->
        TlsObserver.observe_fqdns(fqdns)
      end)

    {:noreply, assign(socket, rechecking: true, recheck_ref: task.ref)}
  end

  @impl true
  def handle_info({ref, outcomes}, %{assigns: %{recheck_ref: ref}} = socket)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    {:noreply,
     socket
     |> end_recheck()
     |> load_all_data()
     |> put_write_failures(TlsObserver.write_failures(outcomes))}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{assigns: %{recheck_ref: ref}} = socket)
      when is_reference(ref) do
    {:noreply,
     socket
     |> end_recheck()
     |> load_all_data()
     |> put_flash(:error, "TLS re-check failed: #{Exception.format_exit(reason)}")}
  end

  def handle_info(:do_sync_registrar, socket) do
    result = Networking.sync_zones_from_registrar()

    socket =
      case result do
        {:ok, _} ->
          socket
          |> load_all_data()
          |> put_flash(:info, "Registrar sync complete!")

        {:error, :no_registrar_configured} ->
          put_flash(socket, :error, "No registrar configured. Set it up in Settings → DNS.")

        {:error, reason} ->
          put_flash(socket, :error, "Sync failed: #{inspect(reason)}")
      end

    {:noreply, assign(socket, :syncing, false)}
  end

  def handle_info({:gateway_ensured, result}, socket) do
    {:noreply, assign_acme_notices(socket, result)}
  end

  # Every setting change arrives here; both reads are ETS lookups, and an unchanged assign
  # renders nothing.
  def handle_info({:setting_changed, _key}, socket) do
    {:noreply, assign_acme_notices(socket, GatewayProvisioner.last_result())}
  end

  # The page offers neither action on a record with an owner, whose next pass would undo it.
  defp owned_message(record),
    do:
      "#{Networking.record_fqdn(record)} is kept in step by #{Networking.owner_name(record.owner)}."

  defp edited_record(%{assigns: %{editing_record_id: nil}}), do: %DnsRecord{}
  defp edited_record(%{assigns: %{editing_record_id: id}}), do: Networking.get_dns_record!(id)

  defp record_form(record, params, opts \\ []) do
    record |> Networking.change_dns_record(record_attrs(params)) |> to_form([as: :record] ++ opts)
  end

  # The dialog has no input for a field the chosen type does not have, so a record that had
  # one loses it when its type changes.
  defp record_attrs(params) when params == %{}, do: %{}

  defp record_attrs(params) do
    %{"priority" => nil, "weight" => nil, "port" => nil}
    |> Map.merge(params)
    |> Map.take(~w(dns_zone_id name type value ttl scope priority weight port))
  end

  # Which of the three the type picked in the dialog has. A changeset's form gives the
  # field's value whether it was typed or was there before.
  defp has_field?(form, field), do: field in DnsRecord.number_fields(form[:type].value)

  defp end_recheck(socket), do: assign(socket, rechecking: false, recheck_ref: nil)

  # A domain whose check could not be saved still shows its previous check on its row,
  # which would otherwise read as this one's.
  defp put_write_failures(socket, []), do: socket

  defp put_write_failures(socket, failures) do
    named = Enum.map_join(failures, "; ", fn {fqdn, reason} -> "#{fqdn} (#{reason})" end)

    put_flash(
      socket,
      :error,
      "Couldn't save the TLS check for #{named}. Its row still shows the previous check."
    )
  end

  defp load_all_data(socket) do
    zones = Networking.list_dns_zones()
    domains = load_domains()
    deployments_without_domain = load_deployments_without_domain()

    all_records =
      Enum.flat_map(zones, fn zone ->
        Networking.list_dns_records_for_zone(zone.id)
        |> Enum.map(&Map.put(&1, :zone_name, zone.name))
      end)

    owner_names =
      all_records
      |> Enum.map(& &1.owner)
      |> Enum.uniq()
      |> Map.new(&{&1, Networking.owner_name(&1)})

    socket
    |> assign(:zones, zones)
    |> assign(:domains, domains)
    |> assign(:tls_tally, Enum.frequencies_by(domains, &tls_tone(tls_state(&1.tls))))
    |> assign_acme_notices(GatewayProvisioner.last_result())
    |> assign(:dns_records, all_records)
    |> assign(:owner_names, owner_names)
    |> assign(:deployments_without_domain, deployments_without_domain)
  end

  defp assign_acme_notices(socket, last_ensure) do
    acme_email_set? = Homelab.Infrastructure.acme_email() != nil

    socket
    |> assign(:acme_email_set?, acme_email_set?)
    |> assign(:acme_account_error, acme_account_error(acme_email_set?, last_ensure))
  end

  # The gateway's last ensure stopped on the account Traefik already holds: while no ACME
  # email is set, `Infrastructure.adopt_registered_acme_email/0` reads it first, and an
  # error there fails the ensure before Traefik is touched. Adoption runs only while no
  # email is set, so once one is, an error left from before describes nothing.
  defp acme_account_error(true = _acme_email_set?, _last_ensure), do: nil

  defp acme_account_error(false, last_ensure) do
    case last_ensure do
      {:error, {kind, _} = error}
      when kind in [:acme_account_unreadable, :acme_account_unparseable] ->
        error

      {:error, {:acme_account_email_invalid, _email} = error} ->
        error

      {:error, {:acme_email_adoption_failed, _email, _reason} = error} ->
        error

      _other ->
        nil
    end
  end

  defp load_domains do
    networking_domains = Networking.list_domains()

    from_networking =
      Enum.map(networking_domains, fn d ->
        %{
          domain: d.fqdn,
          deployment: d.deployment,
          app_name: d.deployment.app_template.name,
          tenant_name: d.deployment.tenant.name,
          exposure_mode: d.exposure_mode,
          zone_name: if(d.dns_zone, do: d.dns_zone.name, else: nil),
          tls: tls_observation(d)
        }
      end)

    from_deployments =
      Deployments.list_deployments()
      |> Enum.filter(fn d -> d.domain && d.domain != "" end)
      |> Enum.reject(fn d ->
        Enum.any?(networking_domains, fn nd -> nd.deployment_id == d.id end)
      end)
      |> Enum.map(fn d ->
        %{
          domain: d.domain,
          deployment: d,
          app_name: d.app_template.name,
          tenant_name: d.tenant.name,
          # The EFFECTIVE exposure. `exposure_mode_override` is what the Access tab writes,
          # and on this page exposure is the whole point — a deployment made private
          # listed itself as public for as long as the override stood.
          exposure_mode: Access.effective_exposure(d),
          zone_name: nil,
          # No `domains` row, so nothing has ever been recorded against this name and
          # there is nowhere to record it. `SyncDomain` creates that row on release, so
          # this is a deployment that predates the step or took a path that skipped it.
          # Said plainly rather than shown as a TLS state it is not.
          tls: :untracked
        }
      end)

    from_networking ++ from_deployments
  end

  # The row as the observer left it. `nil` status means nobody has looked yet, which is
  # a different claim from any status — a domain deployed ten minutes ago has not been
  # found unhealthy, it has not been checked.
  defp tls_observation(%{tls_observed_status: nil}), do: :never_checked

  defp tls_observation(domain) do
    %{
      status: domain.tls_observed_status,
      matched_name: domain.tls_matched_name,
      issuer: domain.tls_issuer,
      checked_at: domain.tls_checked_at,
      expires_at: domain.tls_expires_at,
      # Decided from the same handshake as `status` and written with it (`TlsObserver`):
      # `:failed` once a domain that served a valid certificate stops serving one,
      # `:pending` while it never has.
      lifecycle: domain.tls_status
    }
  end

  defp load_deployments_without_domain do
    Deployments.list_deployments()
    |> Enum.filter(fn d -> !d.domain || d.domain == "" end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      page_title={@page_title}
      tenants={@tenants}
      current_user={@current_user}
      notification_count={@notification_count}
      notifications={@notifications}
      system_status={@system_status}
    >
      <.page_header id="domains-header" title="Domains & DNS">
        <:fact :if={@active_tab == "zones"}>
          <span id="zones-count">{count_label(length(@zones), "zone")}</span>
        </:fact>
        <:fact :if={@active_tab == "domains"}>
          <span id="domains-count">{count_label(length(@domains), "domain")}</span>
        </:fact>
        <:fact :if={@active_tab == "domains" and Map.get(@tls_tally, "success", 0) > 0}>
          <.state id="domains-valid" tone="success">
            {Map.get(@tls_tally, "success")} valid
          </.state>
        </:fact>
        <:fact :if={@active_tab == "domains" and Map.get(@tls_tally, "warning", 0) > 0}>
          <.state id="domains-expiring" tone="warning">
            {Map.get(@tls_tally, "warning")} expiring
          </.state>
        </:fact>
        <:fact :if={@active_tab == "domains" and Map.get(@tls_tally, "error", 0) > 0}>
          <.state id="domains-failing" tone="error">
            {Map.get(@tls_tally, "error")} failing
          </.state>
        </:fact>
        <:fact :if={@active_tab == "records"}>
          <span id="records-count">{count_label(length(@dns_records), "record")}</span>
        </:fact>
        <:actions>
          <div class="hl-row flex-nowrap">
            <%= case @active_tab do %>
              <% "zones" -> %>
                <button
                  :if={@admin?}
                  id="sync-registrar"
                  type="button"
                  phx-click="sync_registrar"
                  disabled={@syncing}
                  class="hl-btn hl-btn-secondary"
                >
                  <.icon
                    name="hero-arrow-path"
                    class={["hl-icon size-4", @syncing && "animate-spin"]}
                  />{if @syncing, do: "Syncing…", else: "Sync from registrar"}
                </button>
                <button
                  :if={@admin?}
                  id="add-zone"
                  type="button"
                  phx-click="open_add_zone"
                  class="hl-btn hl-btn-primary hl-btn-lifted"
                >
                  <.icon name="hero-plus" class="hl-icon size-4" />Add zone
                </button>
              <% "domains" -> %>
                <button
                  :if={@domains != []}
                  id="recheck-tls"
                  type="button"
                  phx-click="recheck_tls"
                  disabled={@rechecking}
                  class="hl-btn hl-btn-secondary"
                >
                  <.icon
                    name="hero-arrow-path"
                    class={["hl-icon size-4", @rechecking && "animate-spin"]}
                  />{if @rechecking, do: "Checking…", else: "Re-check TLS"}
                </button>
                <button
                  :if={@admin?}
                  id="add-domain"
                  type="button"
                  phx-click="open_add_domain"
                  class="hl-btn hl-btn-primary hl-btn-lifted"
                >
                  <.icon name="hero-plus" class="hl-icon size-4" />Add domain
                </button>
              <% "records" -> %>
                <button
                  :if={@admin?}
                  id="add-record"
                  type="button"
                  phx-click="open_add_record"
                  class="hl-btn hl-btn-primary hl-btn-lifted"
                >
                  <.icon name="hero-plus" class="hl-icon size-4" />Add record
                </button>
            <% end %>
          </div>
        </:actions>
      </.page_header>

      <div>
        <.segmented id="domains-sections" label="Section" hang>
          <:option
            :for={tab <- ~w(zones domains records)}
            id={"tab-#{tab}"}
            selected={@active_tab == tab}
            phx-click="switch_tab"
            phx-value-tab={tab}
          >
            {tab_label(tab)}
          </:option>
        </.segmented>
      </div>

      <%= case @active_tab do %>
        <% "zones" -> %>
          <.zones_tab zones={@zones} admin?={@admin?} />
        <% "domains" -> %>
          <.domains_tab
            domains={@domains}
            acme_email_set?={@acme_email_set?}
            acme_account_error={@acme_account_error}
            admin?={@admin?}
          />
        <% "records" -> %>
          <.records_tab dns_records={@dns_records} owner_names={@owner_names} admin?={@admin?} />
      <% end %>

      <.dialog
        :if={@show_modal == :add_zone}
        id="zone-dialog"
        icon="hero-server-stack"
        title={if @editing_zone_id, do: "Edit DNS zone", else: "Add DNS zone"}
        sub={
          if @editing_zone_id,
            do: "Change who answers for this zone",
            else: "Create a new DNS zone for domain management"
        }
        on_cancel="close_modal"
      >
        <.form for={@modal_form} id="add-zone-form" phx-submit="save_zone" class="flex flex-col">
          <.input
            field={@modal_form[:name]}
            type="text"
            label="Zone name"
            placeholder="example.com"
            required
            disabled={@editing_zone_id != nil}
            class="hl-input hl-mono"
          />
          <p :if={@editing_zone_id} id="zone-name-locked" class="hl-subtle mb-3">
            Every record and domain in this zone is scoped to its name, so renaming it
            means recreating them. Delete and re-add the zone to use a different name.
          </p>
          <.input
            field={@modal_form[:provider]}
            type="select"
            label="Provider"
            options={[{"Manual", "manual"}, {"Cloudflare", "cloudflare"}]}
          />
          <p :if={@editing_zone_id} class="hl-subtle mb-3">
            Changing the provider marks the zone unsynced — what the old provider had
            published says nothing about the new one.
          </p>
          <.input
            :if={@editing_zone_id}
            field={@modal_form[:provider_zone_id]}
            type="text"
            label="Provider zone ID"
            placeholder="The provider's own identifier for this zone"
            class="hl-input hl-mono"
          />
        </.form>
        <:actions>
          <.dialog_actions form="add-zone-form" />
        </:actions>
      </.dialog>

      <.dialog
        :if={@show_modal == :add_domain}
        id="domain-dialog"
        icon="hero-globe-alt"
        title="Add domain"
        sub="Assign a domain to a deployment"
        on_cancel="close_modal"
      >
        <.form for={@modal_form} id="add-domain-form" phx-submit="save_domain" class="flex flex-col">
          <.input
            field={@modal_form[:deployment_id]}
            type="select"
            label="Deployment"
            prompt="Select a deployment…"
            options={
              Enum.map(
                @deployments_without_domain,
                &{"#{&1.app_template.name} (#{&1.tenant.name})", &1.id}
              )
            }
            required
          />
          <.input
            field={@modal_form[:dns_zone_id]}
            type="select"
            label="DNS zone (optional)"
            prompt="None (manual)"
            options={Enum.map(@zones, &{&1.name, &1.id})}
          />
          <.input
            field={@modal_form[:domain]}
            type="text"
            label="Domain"
            placeholder="app.example.com"
            required
            class="hl-input hl-mono"
          />
        </.form>
        <:actions>
          <.dialog_actions form="add-domain-form" />
        </:actions>
      </.dialog>

      <.dialog
        :if={@show_modal == :add_record}
        id="record-dialog"
        icon="hero-document-text"
        title={if @editing_record_id, do: "Edit DNS record", else: "Add DNS record"}
        sub={
          if @editing_record_id,
            do: "Change this DNS record and publish it to its zone",
            else: "Create a DNS record in a zone"
        }
        on_cancel="close_modal"
      >
        <%!-- Every select takes its value from `@modal_form`, so editing a record opens
              with its own zone, type and scope selected rather than each list's first
              option, which is what the browser would otherwise post. --%>
        <.form
          for={@modal_form}
          id="add-record-form"
          phx-change="validate_record"
          phx-submit="save_record"
          class="flex flex-col"
        >
          <.input
            field={@modal_form[:dns_zone_id]}
            type="select"
            label="Zone"
            prompt="Select a zone…"
            options={Enum.map(@zones, &{&1.name, &1.id})}
            required
          />
          <div class="grid grid-cols-2 gap-3">
            <.input
              field={@modal_form[:name]}
              type="text"
              label="Name"
              placeholder="www"
              required
              class="hl-input hl-mono"
            />
            <.input
              field={@modal_form[:type]}
              type="select"
              label="Type"
              options={DnsRecord.types()}
            />
          </div>
          <.input
            field={@modal_form[:value]}
            type="text"
            label="Value"
            placeholder={value_placeholder(@modal_form[:type].value)}
            required
            class="hl-input hl-mono"
          />
          <div :if={has_field?(@modal_form, :priority)} class="grid grid-cols-3 gap-3">
            <.input
              field={@modal_form[:priority]}
              type="number"
              label="Priority"
              min="0"
              max="65535"
              required
            />
            <.input
              :if={has_field?(@modal_form, :weight)}
              field={@modal_form[:weight]}
              type="number"
              label="Weight"
              min="0"
              max="65535"
              required
            />
            <.input
              :if={has_field?(@modal_form, :port)}
              field={@modal_form[:port]}
              type="number"
              label="Port"
              min="0"
              max="65535"
              required
            />
          </div>
          <div class="grid grid-cols-2 gap-3">
            <.input field={@modal_form[:ttl]} type="number" label="TTL" />
            <.input
              field={@modal_form[:scope]}
              type="select"
              label="Scope"
              options={[{"Public", "public"}, {"Internal", "internal"}, {"Both", "both"}]}
            />
          </div>
        </.form>
        <:actions>
          <.dialog_actions form="add-record-form" />
        </:actions>
      </.dialog>
    </Layouts.app>
    """
  end

  # --- Tab Components ---

  attr :zones, :list, required: true
  attr :admin?, :boolean, required: true

  defp zones_tab(assigns) do
    ~H"""
    <.table_well :if={@zones != []} id="zones-table" rows={@zones} row_id={&"zone-#{&1.id}"}>
      <:col :let={zone} label="Zone" mono>{zone.name}</:col>
      <:col :let={zone} label="Provider">{String.capitalize(zone.provider || "manual")}</:col>
      <:col :let={zone} label="Records" num>{length(zone.dns_records)}</:col>
      <:col :let={zone} label="Status">
        <.pill tone={sync_tone(zone.sync_status)}>{format_sync_status(zone.sync_status)}</.pill>
      </:col>
      <:action :let={zone} :if={@admin?}>
        <.overflow_menu id={"zone-#{zone.id}-menu"} label={"Actions for #{zone.name}"}>
          <:item
            id={"zone-#{zone.id}-edit"}
            icon="hero-pencil-square"
            on_click="open_edit_zone"
            phx-value-id={zone.id}
          >
            Edit zone…
          </:item>
          <:item
            id={"zone-#{zone.id}-delete"}
            icon="hero-trash"
            danger
            on_click="delete_zone"
            phx-value-id={zone.id}
            data-confirm="Delete this zone and all its records?"
          >
            Delete zone
          </:item>
        </.overflow_menu>
      </:action>
    </.table_well>

    <.empty_state :if={@zones == []} id="zones-empty" icon="hero-server-stack" title="No DNS zones">
      Add a zone manually or sync from your registrar.
    </.empty_state>
    """
  end

  attr :domains, :list, required: true
  attr :acme_email_set?, :boolean, required: true
  attr :acme_account_error, :any, required: true
  attr :admin?, :boolean, required: true

  defp domains_tab(assigns) do
    ~H"""
    <.notice
      :if={@acme_account_error}
      id="acme-account-error"
      tone="error"
      title={acme_account_error_title(@acme_account_error)}
    >
      {acme_account_error_text(@acme_account_error)} Traefik is left running as it is.
      Setting an ACME email under
      <.link :if={@admin?} id="acme-account-settings-link" navigate={~p"/settings?section=dns"}>
        Settings › DNS & Domains › TLS certificates
      </.link>
      <span :if={!@admin?}>Settings › DNS & Domains › TLS certificates</span>
      skips this read.
      <:details>{inspect(@acme_account_error)}</:details>
    </.notice>

    <%!-- `Infrastructure.acme_ready?/0` holds the ACME resolver back without an email.
          An install whose Traefik already holds an account has its address adopted
          (`adopt_registered_acme_email/0`), so this shows only where no name gets a
          certificate until the operator sets one. --%>
    <.notice
      :if={!@acme_email_set? and is_nil(@acme_account_error)}
      id="acme-email-missing"
      tone="warning"
      title="Certificates are on hold"
    >
      Let's Encrypt is not asked for certificates until an ACME email is set under
      <.link :if={@admin?} id="acme-email-settings-link" navigate={~p"/settings?section=dns"}>
        Settings › DNS & Domains › TLS certificates
      </.link>
      <span :if={!@admin?}>Settings › DNS & Domains › TLS certificates</span>
    </.notice>

    <.table_well
      :if={@domains != []}
      id="domains-table"
      rows={@domains}
      row_id={&("domain-" <> String.replace(&1.domain, ".", "-"))}
    >
      <:col :let={domain} label="Domain" mono>{domain.domain}</:col>
      <:col :let={domain} label="App">
        {domain.app_name} <span class="hl-subtle">{domain.tenant_name}</span>
      </:col>
      <:col :let={domain} label="Zone">
        <span :if={domain.zone_name} class="hl-mono">{domain.zone_name}</span>
        <span :if={is_nil(domain.zone_name)} class="text-ink-faint">Unlinked</span>
      </:col>
      <:col :let={domain} label="TLS"><.tls_cell tls={domain.tls} /></:col>
      <:col :let={domain} label="Exposure">
        <.pill tone={exposure_tone(domain.exposure_mode)}>
          {format_exposure(domain.exposure_mode)}
        </.pill>
      </:col>
    </.table_well>

    <.empty_state
      :if={@domains == []}
      id="domains-empty"
      icon="hero-globe-alt"
      title="No domains configured"
    >
      Assign a domain to a deployment to expose it with a custom hostname.
    </.empty_state>
    """
  end

  defp acme_account_error_title({:acme_account_unreadable, _reason}),
    do: "Traefik's Let's Encrypt account could not be read"

  defp acme_account_error_title({:acme_account_unparseable, _reason}),
    do: "Traefik's Let's Encrypt account is not in Traefik's format"

  defp acme_account_error_title({:acme_account_email_invalid, _email}),
    do: "Traefik's Let's Encrypt account has an address the ACME email refuses"

  defp acme_account_error_title({:acme_email_adoption_failed, _email, _reason}),
    do: "The address of Traefik's Let's Encrypt account could not be saved"

  defp acme_account_error_text({:acme_account_unreadable, _reason}) do
    "Docker could not hand over /letsencrypt/acme.json from homelab-traefik, so the " <>
      "address the account is registered with cannot be adopted as the ACME email."
  end

  defp acme_account_error_text({:acme_account_unparseable, _reason}) do
    "/letsencrypt/acme.json in homelab-traefik is not a JSON object of resolvers and " <>
      "their accounts, so the address the account is registered with cannot be adopted " <>
      "as the ACME email."
  end

  defp acme_account_error_text({:acme_account_email_invalid, email}) do
    "The account in /letsencrypt/acme.json is registered as #{email}, which is not one " <>
      "email address on a domain name, so it is not adopted as the ACME email."
  end

  defp acme_account_error_text({:acme_email_adoption_failed, email, _reason}) do
    "The account in /letsencrypt/acme.json is registered as #{email}, and saving it as " <>
      "the ACME email failed."
  end

  attr :dns_records, :list, required: true
  attr :owner_names, :map, required: true, doc: "what each record's owner is called"
  attr :admin?, :boolean, required: true

  defp records_tab(assigns) do
    ~H"""
    <.table_well
      :if={@dns_records != []}
      id="records-table"
      rows={@dns_records}
      row_id={&"record-#{&1.id}"}
    >
      <:col :let={record} label="Name" mono>{record.name}</:col>
      <:col :let={record} label="Type"><span class="hl-tag hl-mono">{record.type}</span></:col>
      <:col :let={record} label="Value" mono>
        <span
          id={"record-#{record.id}-value"}
          class="block max-w-[200px] truncate"
          title={record_value(record)}
        >
          {record_value(record)}
        </span>
      </:col>
      <:col :let={record} label="Zone" mono>{record.zone_name}</:col>
      <:col :let={record} label="Scope">
        <span class="inline-flex items-center gap-1.5 whitespace-nowrap">
          <.icon name={scope_icon(record.scope)} class="hl-icon size-4 text-ink-subtle" />
          {format_scope(record.scope)}
        </span>
      </:col>
      <:col :let={record} label="Managed">
        <span id={"record-#{record.id}-managed"}>
          {if record.managed, do: "Auto", else: "Manual"}
        </span>
        <div :if={record.owner} id={"record-#{record.id}-owner"} class="hl-subtle">
          {@owner_names[record.owner]}
        </div>
        <%!-- A record that never reached its provider used to look exactly like one
              serving traffic: every failure was swallowed and the flash said success.
              The flash is gone by the next page load; this is not. --%>
        <div :if={record.last_sync_error} class="mt-1">
          <.state
            id={"record-#{record.id}-unpublished"}
            tone="error"
            title={record.last_sync_error}
          >
            Not published
          </.state>
        </div>
      </:col>
      <:action :let={record} :if={@admin?}>
        <.overflow_menu
          :if={is_nil(record.owner)}
          id={"record-#{record.id}-menu"}
          label={"Actions for #{record.name}"}
        >
          <:item
            id={"record-#{record.id}-edit"}
            icon="hero-pencil-square"
            on_click="open_edit_record"
            phx-value-id={record.id}
          >
            Edit record…
          </:item>
          <:item
            id={"record-#{record.id}-delete"}
            icon="hero-trash"
            danger
            on_click="delete_record"
            phx-value-id={record.id}
            data-confirm="Delete this DNS record?"
          >
            Delete record
          </:item>
        </.overflow_menu>
      </:action>
    </.table_well>

    <.empty_state
      :if={@dns_records == []}
      id="records-empty"
      icon="hero-document-text"
      title="No DNS records"
    >
      Records are created automatically when you deploy with a domain, or you can add them manually.
    </.empty_state>
    """
  end

  # --- Component Helpers ---

  # Cancel, then Save for the form in the dialog's body. The dialog's foot sits outside
  # the <form>, so Save names its form.
  attr :form, :string, required: true

  defp dialog_actions(assigns) do
    ~H"""
    <button id={"#{@form}-cancel"} type="button" class="hl-btn" phx-click="close_modal">
      Cancel
    </button>
    <.button id={"#{@form}-save"} type="submit" form={@form} variant="primary" label="Save" />
    """
  end

  defp count_label(1, noun), do: "1 #{noun}"
  defp count_label(count, noun), do: "#{count} #{noun}s"

  defp sync_tone(:synced), do: "success"
  defp sync_tone(:pending), do: "warning"
  defp sync_tone(:error), do: "error"
  defp sync_tone(_), do: "neutral"

  defp format_sync_status(:synced), do: "Synced"
  defp format_sync_status(:pending), do: "Pending"
  defp format_sync_status(:error), do: "Error"
  defp format_sync_status(s), do: to_string(s)

  # The certificate the name was last seen serving, read from the row rather than from a
  # handshake opened on render. Three parts, because a stored reading needs all three to
  # be honest: what was seen, which name on the certificate covered this domain, and how
  # long ago we looked.
  attr :tls, :any, required: true

  defp tls_cell(assigns) do
    assigns =
      assign(assigns,
        state: tls_state(assigns.tls),
        detail: tls_detail(assigns.tls),
        checked: tls_checked_ago(assigns.tls)
      )

    ~H"""
    <.pill tone={tls_tone(@state)} data-tls-status={@state}>{format_tls(@state)}</.pill>
    <div :if={@detail} class={["hl-subtle mt-1", certificate_detail?(@tls) && "hl-mono"]}>
      {@detail}
    </div>
    <div :if={@checked} class="hl-subtle mt-0.5">{@checked}</div>
    """
  end

  defp tls_state(:untracked), do: :untracked
  defp tls_state(:never_checked), do: :never_checked
  defp tls_state(%{status: status}), do: status

  defp tls_tone(:valid), do: "success"
  defp tls_tone(:expiring), do: "warning"
  defp tls_tone(state) when state in [:untracked, :never_checked], do: "neutral"
  defp tls_tone(_), do: "error"

  defp format_tls(:valid), do: "Valid"
  defp format_tls(:expiring), do: "Expiring"
  defp format_tls(:expired), do: "Expired"
  defp format_tls(:self_signed), do: "Default cert"
  defp format_tls(:name_mismatch), do: "Wrong name"
  defp format_tls(:unreachable), do: "No handshake"
  defp format_tls(:never_checked), do: "Never checked"
  defp format_tls(:untracked), do: "Untracked"

  # Names and dates read off the certificate are machine values; the other details are
  # sentences about why there is no usable certificate.
  defp certificate_detail?(%{status: status}), do: status in [:valid, :expiring, :expired]
  defp certificate_detail?(_), do: false

  # The wildcard case is the one worth naming explicitly: it is why a domain nobody ever
  # requested a certificate for is nonetheless served over real TLS.
  defp tls_detail(%{status: status, matched_name: "*." <> _ = wildcard} = tls)
       when status in [:valid, :expiring],
       do: [wildcard, expiry_detail(tls)] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")

  defp tls_detail(%{status: status} = tls) when status in [:valid, :expiring],
    do: expiry_detail(tls)

  defp tls_detail(%{status: :self_signed, lifecycle: :failed}),
    do: "Previously served a valid certificate"

  defp tls_detail(%{status: :self_signed}), do: "ACME never issued"

  defp tls_detail(%{status: :name_mismatch}), do: "Certificate is for another name"

  defp tls_detail(%{status: :unreachable}), do: "Nothing answering on :443"

  defp tls_detail(%{status: :expired, expires_at: %DateTime{} = at}),
    do: "Expired #{abs(DateTime.diff(at, DateTime.utc_now(), :day))}d ago"

  defp tls_detail(:untracked), do: "No domain record. Redeploy to create one."
  defp tls_detail(_), do: nil

  defp expiry_detail(%{expires_at: %DateTime{} = at}),
    do: "Expires in #{DateTime.diff(at, DateTime.utc_now(), :day)}d"

  defp expiry_detail(_), do: nil

  # A status with no age is not a claim anyone can act on: "Valid" six hours old and
  # "Valid" three weeks old mean different things.
  defp tls_checked_ago(%{checked_at: %DateTime{} = at}) do
    case DateTime.diff(DateTime.utc_now(), at, :second) do
      s when s < 120 -> "Checked just now"
      s when s < 5400 -> "Checked #{div(s, 60)}m ago"
      s when s < 172_800 -> "Checked #{div(s, 3600)}h ago"
      s -> "Checked #{div(s, 86_400)}d ago"
    end
  end

  defp tls_checked_ago(_), do: nil

  # As a zone file writes it: `10 mail.example.com`, or `0 1 993 mail.example.com`.
  defp record_value(record) do
    [record.priority, record.weight, record.port, record.value]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp value_placeholder(type) when type in ~w(MX SRV), do: "mail.example.com"
  defp value_placeholder(_type), do: "192.168.1.10"

  defp scope_icon(:public), do: "hero-globe-alt-mini"
  defp scope_icon(:internal), do: "hero-home-mini"
  defp scope_icon(:both), do: "hero-arrows-right-left-mini"
  defp scope_icon(_), do: "hero-question-mark-circle-mini"

  defp format_scope(:public), do: "Public"
  defp format_scope(:internal), do: "Internal"
  defp format_scope(:both), do: "Both"
  defp format_scope(s), do: to_string(s)

  defp exposure_tone(:sso_protected), do: "success"
  defp exposure_tone(:public), do: "warning"
  defp exposure_tone(_), do: "neutral"

  defp format_exposure(:sso_protected), do: "SSO"
  defp format_exposure(:private), do: "LAN only"
  defp format_exposure(:public), do: "Public"
  defp format_exposure(mode), do: to_string(mode)

  defp tab_label("zones"), do: "DNS Zones"
  defp tab_label("domains"), do: "Domains"
  defp tab_label("records"), do: "DNS Records"
  defp tab_label(t), do: t
end
