defmodule HomelabWeb.SettingsLive do
  use HomelabWeb, :live_view

  alias Homelab.Tenants
  alias Homelab.Settings
  alias Homelab.Accounts
  alias Homelab.Auth.{KnownIssuer, OidcDiscovery}
  alias Homelab.Docker.Client, as: DockerClient
  alias Homelab.Infrastructure.DaemonFacts
  alias Homelab.Networking.Hostname
  alias Homelab.Deployments.{Adoption, AdoptionPolicy, PermanentHome, Reclaim}
  alias Homelab.Deployments.{NetworkRange, Releases, RouteMove}
  alias Homelab.Infrastructure.SwarmSettings
  alias Homelab.Observability
  alias Homelab.Observability.{ReplacedApps, Stack, StackLink, Stacks}
  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.SelfRestart
  alias Homelab.SignInProvider
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.Reconciler
  alias Homelab.Stalwart
  alias Homelab.Backups
  alias Homelab.Backups.Destination
  alias Homelab.Backups.Failure
  alias Homelab.Backups.Instance
  alias Homelab.Backups.Inventory
  alias Homelab.Backups.Keys, as: BackupKeys
  alias Homelab.Backups.Retention
  alias Homelab.Backups.TargetConfig

  alias HomelabWeb.ProviderLive.Confirm
  alias HomelabWeb.SecretReveal

  alias HomelabWeb.SettingsLive.{
    AuthenticationSection,
    BackupsSection,
    CatalogSection,
    DnsSection,
    GeneralSection,
    HomelabData,
    ImportSection,
    InfrastructureSection,
    LinkStack,
    MailSection,
    ObservabilitySection,
    PendingChanges,
    ProviderSection,
    RegistriesSection,
    RegistrySection,
    UsersSection
  }

  @nav [
    {"Instance",
     [
       {"general", "General"},
       {"authentication", "Authentication"},
       {"infrastructure", "Infrastructure"},
       {"dns", "DNS & Domains"},
       {"mail", "Mail"}
     ]},
    {"Images", [{"registry", "Registry"}, {"registries", "Registries"}, {"catalog", "Catalog"}]},
    {"Data", [{"backups", "Backups"}, {"import", "Import"}, {"observability", "Observability"}]},
    {"Access", [{"users", "Users"}]}
  ]

  @sections for {_group, items} <- @nav, {id, _label} <- items, do: id

  # How often the Observability section reads again what is arriving.
  @observability_refresh_ms 10_000

  # How often at most the Infrastructure section reads again where the moves stand.
  @route_move_refresh_ms 2_000

  # How often the Mail section says again how old its last check is, and how old that gets
  # before Docker and the DNS provider are asked again.
  @mail_tick_ms 10_000
  @mail_check_s 60

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Homelab.PubSub, Instance.topic())
      Phoenix.PubSub.subscribe(Homelab.PubSub, Releases.topic())
    end

    tenants = Tenants.list_active_tenants()

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:tenants, tenants)
      |> assign(:nav, @nav)
      |> assign(:hiab_version, hiab_version())
      |> assign(:active_section, "general")
      |> assign(:route_move_refresh, nil)
      |> reset_settings_form()
      |> load_section_data("general")
      |> assign_header()
      |> ProviderSection.attach(&reload_provider/1)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, uri, socket) do
    section = params["section"] || "general"
    section = if section in @sections, do: section, else: "general"

    {:noreply,
     socket
     |> assign(:own_address?, Confirm.own_address?(uri))
     |> assign(:active_section, section)
     |> reset_settings_form()
     |> load_section_data(section)}
  end

  @impl true
  def handle_event("switch_section", %{"section" => section}, socket) do
    {:noreply,
     socket
     |> assign(:active_section, section)
     |> reset_settings_form()
     |> push_patch(to: ~p"/settings?section=#{section}")
     |> load_section_data(section)}
  end

  def handle_event("settings_change", params, socket) do
    namespaces = socket.assigns |> settings_groups() |> Enum.map(& &1.ns)

    {:noreply,
     socket
     |> assign(:settings_params, Map.take(params, namespaces))
     |> assign_changes()}
  end

  # Runs the save of every group with a change, and only those. A group whose save fails
  # keeps what was typed into it, so its fields stay in the save bar; the others reload.
  def handle_event("save_settings", params, socket) do
    changed =
      socket.assigns |> settings_groups() |> Enum.filter(&PendingChanges.changed?(&1, params))

    flash = socket.assigns.flash

    {socket, failed, notes} =
      Enum.reduce(changed, {socket, [], %{}}, fn group, {socket, failed, notes} ->
        {status, socket} = save_group(group, Map.get(params, group.ns, %{}), clear_flash(socket))
        notes = note_flash(notes, socket.assigns.flash)
        failed = if status == :error, do: failed ++ [group], else: failed

        {socket, failed, notes}
      end)

    socket =
      socket
      |> restore_flash(flash, notes)
      |> assign(:settings_params, PendingChanges.only(failed, params))
      |> assign_header()

    socket = if failed == [], do: update(socket, :settings_rev, &(&1 + 1)), else: socket

    {:noreply, assign_changes(socket)}
  end

  def handle_event("discard_settings", _params, socket) do
    {:noreply, socket |> reset_settings_form() |> assign_changes()}
  end

  def handle_event("restart_hiab", _params, socket), do: {:noreply, restart_hiab(socket)}

  def handle_event("ask_unlink_stack", _params, socket),
    do: {:noreply, assign(socket, :confirm_unlink?, true)}

  def handle_event("cancel_unlink_stack", _params, socket),
    do: {:noreply, assign(socket, :confirm_unlink?, false)}

  def handle_event("unlink_stack", _params, socket) do
    socket = assign(socket, :confirm_unlink?, false)

    with :ok <- restart_possible(),
         :ok <- Stacks.unlink() do
      {:noreply,
       socket
       |> put_flash(:info, "The observability stack is unlinked. Its apps are still running.")
       |> reset_settings_form()
       |> load_section_data("observability")
       |> restart_if_needed()}
    else
      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "The stack was not unlinked. " <> stack_error(reason))
         |> load_section_data("observability")}
    end
  end

  def handle_event("open_stack_link", _params, socket) do
    case LinkStack.open(socket.assigns.observability.stack) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, "No space has apps to link any more.")
         |> load_section_data("observability")}

      link ->
        {:noreply, assign(socket, :stack_link, link)}
    end
  end

  def handle_event(event, _params, %{assigns: %{stack_link: link}} = socket)
      when event in ~w(close_stack_link change_stack_link set_stack_link_action
                       submit_stack_link keep_stack_apps replace_stack_apps) and
             (is_nil(link) or link.linking?),
      do: {:noreply, socket}

  def handle_event("close_stack_link", _params, socket),
    do: {:noreply, assign(socket, :stack_link, nil)}

  def handle_event("change_stack_link", %{"link" => params}, socket),
    do: {:noreply, update(socket, :stack_link, &LinkStack.change(&1, params))}

  def handle_event("set_stack_link_action", %{"role" => role, "action" => action}, socket),
    do: {:noreply, update(socket, :stack_link, &LinkStack.set_action(&1, role, action))}

  # Replacing is confirmed against what is in the volumes, which takes a while to read.
  def handle_event("submit_stack_link", %{"link" => params}, socket) do
    link = LinkStack.change(socket.assigns.stack_link, params)

    case {LinkStack.valid?(link), link.replaced} do
      {false, _replaced} ->
        {:noreply, assign(socket, :stack_link, link)}

      {true, []} ->
        {:noreply, link_stack(socket, link)}

      {true, replaced} ->
        {:noreply,
         socket
         |> assign(:stack_link, %{link | replacing: :reading})
         |> start_async(:read_replaced_apps, fn -> ReplacedApps.read(replaced) end)}
    end
  end

  def handle_event("keep_stack_apps", _params, socket) do
    {:noreply,
     socket
     |> cancel_async(:read_replaced_apps)
     |> update(:stack_link, &%{&1 | replacing: nil})}
  end

  def handle_event(
        "replace_stack_apps",
        _params,
        %{assigns: %{stack_link: %{replacing: {:ok, _apps}} = link}} = socket
      ),
      do: {:noreply, link_stack(socket, link)}

  def handle_event("replace_stack_apps", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_mail_password", %{"account" => account}, socket),
    do: {:noreply, update(socket, :mail_revealed, &SecretReveal.toggle(&1, account))}

  def handle_event("publish_mail_records", _params, %{assigns: %{mail_publishing?: true}} = s),
    do: {:noreply, s}

  def handle_event("publish_mail_records", _params, socket) do
    server = socket.assigns.mail.server

    {:noreply,
     socket
     |> assign(:mail_publishing?, true)
     |> start_async(:publish_mail_records, fn ->
       to_the_end(fn -> Stalwart.Records.publish_again(server) end)
     end)}
  end

  def handle_event("ask_remove_mail", _params, %{assigns: %{mail_removing: nil}} = socket),
    do: {:noreply, assign(socket, :mail_removing, :asking)}

  def handle_event("ask_remove_mail", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_remove_mail", _params, %{assigns: %{mail_removing: :asking}} = socket),
    do: {:noreply, assign(socket, :mail_removing, nil)}

  def handle_event("cancel_remove_mail", _params, socket), do: {:noreply, socket}

  # It outlives the page: stopped halfway, it would leave the app without its records.
  def handle_event("remove_mail", _params, %{assigns: %{mail_removing: :asking}} = socket) do
    %{deployment: deployment} = socket.assigns.mail.server

    {:noreply,
     socket
     |> assign(:mail_removing, :removing)
     |> start_async(:remove_mail, fn ->
       to_the_end(fn -> Stalwart.remove(deployment) end)
     end)}
  end

  def handle_event("remove_mail", _params, socket), do: {:noreply, socket}

  # The kind is a hidden field the form submits, so choosing one is an unsaved change like
  # any other.
  def handle_event("select_backup_target_kind", %{"kind" => kind}, socket) do
    params =
      Map.update(
        socket.assigns.settings_params,
        "target",
        %{"kind" => kind},
        &Map.put(&1, "kind", kind)
      )

    {:noreply, socket |> assign(:settings_params, params) |> assign_changes()}
  end

  def handle_event("use_backup_folder", _params, socket) do
    socket =
      case Destination.accept() do
        {:ok, _target, config} ->
          put_flash(socket, :info, "Backups will be written to #{config.root}.")

        {:error, reason} ->
          put_flash(socket, :error, target_error_message(reason))
      end

    :ok = Backups.announce_destination_change()

    {:noreply,
     socket
     |> assign_backup_target()
     |> assign(:homelab_data, HomelabData.load())
     |> look_at_archives()}
  end

  def handle_event("generate_recovery_key", _params, socket) do
    # Revealed straight away: a key the operator never saw is a key they cannot escrow,
    # and escrow is the only thing standing between a dead machine and unreadable backups.
    key = BackupKeys.generate!()

    {:noreply,
     socket
     |> assign_recovery_key()
     |> assign(:revealed_recovery_key, BackupKeys.format(key))
     |> assign(:homelab_data, HomelabData.load())
     # The backups there are need the key that was there before.
     |> look_at_archives()}
  end

  def handle_event("reveal_recovery_key", _params, socket) do
    socket = assign_recovery_key(socket)

    case BackupKeys.read() do
      {:ok, key} ->
        {:noreply, assign(socket, :revealed_recovery_key, BackupKeys.format(key))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "There is no recovery key to show any more.")}
    end
  end

  def handle_event("hide_recovery_key", _params, socket) do
    {:noreply, assign(socket, :revealed_recovery_key, nil)}
  end

  # What is confirmed is the key on the page: the one in use can be another by now.
  def handle_event("confirm_recovery_key_escrow", _params, socket) do
    shown = socket.assigns.revealed_recovery_key

    with {:ok, key} <- BackupKeys.read(),
         ^shown <- BackupKeys.format(key),
         :ok <- BackupKeys.mark_escrowed() do
      {:noreply,
       socket
       |> assign_recovery_key()
       |> assign(:homelab_data, HomelabData.load())
       |> put_flash(:info, "Recovery key marked as stored.")}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, put_flash(socket, :error, Settings.describe_refusal(changeset))}

      _another_or_none ->
        {:noreply,
         socket
         |> assign_recovery_key()
         |> put_flash(:error, "That is not the recovery key in use any more. Reveal it again.")}
    end
  end

  # The button follows the backup, not the click: a click only queues one.
  def handle_event("back_up_hiab", _params, socket) do
    socket =
      case Instance.request_backup() do
        {:ok, _backup} ->
          BackupScheduler.check_now()
          socket

        {:error, :in_flight} ->
          socket

        {:error, reason} ->
          %{summary: summary, fix: fix} = Failure.describe(reason)
          put_flash(socket, :error, "#{summary} #{fix}")
      end

    {:noreply, assign(socket, :homelab_data, HomelabData.load())}
  end

  # The issuer on screen, typed or saved: the check is how an operator finds out whether
  # an edit will work before saving it.
  def handle_event("test_oidc", _params, socket) do
    issuer =
      socket.assigns.settings_params
      |> shown("oidc", "issuer", socket.assigns.oidc_issuer)
      |> String.trim()

    {:noreply, assign(socket, :oidc_check, oidc_check(issuer))}
  end

  # The provider is asked again, for the operator agreed to the issuer on screen only.
  def handle_event("accept_oidc_issuer", _params, socket) do
    issuer = Settings.get("oidc_issuer", "")

    case {oidc_check(issuer), socket.assigns.oidc_check} do
      {%{accept: named}, %{accept: named}} ->
        case put_group([KnownIssuer.change(issuer, named)], socket) do
          :ok -> {:noreply, assign(socket, :oidc_check, oidc_check(issuer))}
          {:error, socket} -> {:noreply, socket}
        end

      {check, _shown} ->
        {:noreply, assign(socket, :oidc_check, check)}
    end
  end

  def handle_event("enable_registry", _params, socket) do
    socket =
      case Settings.set("registry_enabled", "true") do
        {:ok, _setting} ->
          provision_registry(socket)

        {:error, changeset} ->
          put_flash(
            socket,
            :error,
            "The registry was not enabled. " <> Settings.describe_refusal(changeset)
          )
      end

    {:noreply, load_section_data(socket, "registry")}
  end

  # A container that could not be removed may still be serving, so the registry stays
  # enabled and the flash names the container.
  def handle_event("disable_registry", _params, socket) do
    socket =
      case Homelab.Infrastructure.Registry.teardown() do
        :ok ->
          case Settings.set("registry_enabled", "false") do
            {:ok, _setting} ->
              put_flash(socket, :info, "Registry stopped. Data volumes were kept.")

            {:error, changeset} ->
              put_flash(
                socket,
                :error,
                "The registry was stopped, but it is still recorded as enabled. " <>
                  Settings.describe_refusal(changeset)
              )
          end

        {:error, {container, reason}} ->
          put_flash(
            socket,
            :error,
            "The registry was not stopped: #{container} could not be removed (#{inspect(reason)})."
          )
      end

    {:noreply, load_section_data(socket, "registry")}
  end

  def handle_event("run_discovery", _params, socket) do
    case Homelab.Deployments.AdoptionPlanner.review() do
      {:ok, services} ->
        {:noreply,
         socket
         |> assign(:import_services, services)
         |> assign_existing_adoptions(services)
         # Anything already imported starts UNCHECKED. Discovery cannot tell a fresh
         # candidate from one a failed run already produced rows for — the original is
         # untouched and carries no `homelab.managed` label either way — so pre-selecting
         # it would make "Apply" the default action on a retry the operator has not yet
         # decided to make.
         |> assign(:import_selected, default_selection(services))
         |> assign(:import_plan, nil)
         |> assign(:import_error, nil)
         |> assign(:adoption_root, resolved_root(AdoptionPolicy.fetch_adoption_root()))
         |> assign(:adoption_total, container_total())}

      {:error, :adoption_root_unconfigured} ->
        {:noreply,
         socket
         |> assign(:import_services, [])
         |> assign(:import_error, AdoptionPolicy.unconfigured_message())}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:import_services, [])
         |> assign(:import_error, "Discovery failed: #{inspect(reason)}")}
    end
  end

  def handle_event("toggle_import_service", %{"name" => name}, socket) do
    selected = socket.assigns.import_selected

    selected =
      if MapSet.member?(selected, name),
        do: MapSet.delete(selected, name),
        else: MapSet.put(selected, name)

    # Selection changed — any previewed plan is now stale.
    {:noreply, assign(socket, import_selected: selected, import_plan: nil)}
  end

  def handle_event("preview_plan", _params, socket) do
    {:noreply, assign(socket, :import_plan, build_import_plan(socket))}
  end

  # Copy the data into a plane-owned home, or mount the original folder as-is. Changing it
  # invalidates any previewed plan — the two produce different steps AND different volumes.
  def handle_event("select_import_strategy", %{"strategy" => strategy}, socket)
      when strategy in ["migrate", "in_place"] do
    {:noreply,
     socket
     |> assign(:import_strategy, String.to_existing_atom(strategy))
     |> assign(:import_plan, nil)}
  end

  def handle_event("select_import_tenant", %{"tenant_id" => id}, socket) do
    {:noreply, assign(socket, :import_tenant_id, String.to_integer(id))}
  end

  def handle_event("apply_import", _params, socket) do
    tenant_id = socket.assigns.import_tenant_id
    # Rebuild the plan from the current selection so a stale assign can't be applied.
    plan = build_import_plan(socket)

    cond do
      is_nil(tenant_id) ->
        {:noreply, put_flash(socket, :error, "Choose a space to import into first.")}

      plan.services == [] ->
        {:noreply, put_flash(socket, :error, "Select at least one service to import.")}

      true ->
        case Homelab.Deployments.apply_adoption_plan(plan, tenant_id: tenant_id) do
          {:ok, results} ->
            {:noreply,
             socket
             |> put_flash(:info, "Import started — #{length(results)} release(s) running.")
             |> assign(
               :import_result,
               Enum.map(results, fn r ->
                 %{service: r.service, deployment_id: r.deployment.id, release_id: r.release.id}
               end)
             )
             |> assign(:import_plan, nil)}

          {:error, {service, reason}} ->
            {:noreply,
             put_flash(socket, :error, "Import failed for #{service}: #{import_error(reason)}")}
        end
    end
  end

  # The only exit from a release that got stuck (interrupted mid-compensation, before the
  # recent fix). It marks the release terminal and touches NOTHING else — see
  # `Releases.abandon_release/2` for why driving a distrusted release through compensation
  # is deliberately not offered anywhere in this UI. A move onto a route network is the
  # exception, and puts the app's previous container back (`Deployments.abandon_release/2`).
  def handle_event("abandon_release", %{"id" => id}, socket) do
    case Homelab.Deployments.Releases.get_release(String.to_integer(id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "That release no longer exists.")}

      release ->
        case Homelab.Deployments.abandon_release(release, by: current_user_label(socket)) do
          {:ok, abandoned} ->
            {:noreply,
             socket
             |> refresh_existing_adoptions()
             |> load_section_data("import")
             |> put_flash(:info, abandoned_flash(abandoned))}

          {:noop, _} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               already_over(release)
             )}
        end
    end
  end

  def handle_event("reclaim_deployment", %{"id" => id}, socket) do
    deployment = Homelab.Deployments.get_deployment!(String.to_integer(id))

    # The pull, the service removal and the re-deploy run as a release, so the operator
    # is taken to the deployment's Releases tab, which shows it live and how it ends.
    case Reclaim.reclaim(deployment) do
      {:ok, _release} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "#{deployment.app_template.name}: release planned, watch the Releases tab."
         )
         |> push_navigate(to: ~p"/deployments/#{deployment.id}?tab=releases")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not reclaim it — #{reclaim_error(reason)}")}
    end
  end

  def handle_event("save_orchestrator", %{"driver" => driver_id}, socket) do
    case Homelab.Config.put_orchestrator(driver_id) do
      {:ok, module} ->
        {:noreply,
         socket
         |> assign(:selected_orchestrator, module.driver_id())
         |> assign(:orchestrator_error, nil)
         |> put_flash(:info, "Orchestrator updated!")}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Orchestrator not saved: " <> Homelab.Config.describe_orchestrator_error(reason)
         )}
    end
  end

  def handle_event("save_gateway", %{"driver" => driver_id}, socket) do
    case Settings.set("gateway", driver_id) do
      {:ok, _setting} ->
        {:noreply,
         socket
         |> assign(:selected_gateway, driver_id)
         |> put_flash(:info, "Gateway updated!")}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, Settings.describe_refusal(changeset))}
    end
  end

  # Deleting `setup_completed` is not a navigation aid: every page but the wizard is closed
  # until it is finished again, and the wizard to everybody but an administrator. Two
  # guards, besides the route's `:require_admin`:
  #
  #   * admin only: a member could otherwise close HIAB for everybody.
  #   * refuse without OIDC: re-running setup with a working issuer/client id is
  #     recoverable -- an administrator signs in and finishes the wizard. Without one
  #     nobody can sign in again except by break-glass.
  def handle_event("rerun_setup", _params, socket) do
    cond do
      not admin?(socket) ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Only an admin can re-run the setup wizard."
         )}

      not oidc_configured?() ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Refusing to re-run setup: no OIDC Issuer URL and Client ID are configured. Until the wizard is finished again only an administrator can open HIAB, and without a working provider nobody can sign in as one. Configure Authentication first."
         )}

      true ->
        Settings.delete("setup_completed")
        {:noreply, push_navigate(socket, to: ~p"/setup")}
    end
  end

  # Clearing the latch is all this does. The redirect flags are already baked into the
  # running proxy and `traefik_config_drifted?/2` only ever detects ADDED flags, so the
  # container has to be recreated from the (now redirect-less) template for the change
  # to mean anything.
  def handle_event("disable_tls_enforcement", _params, socket) do
    Settings.delete(Homelab.Infrastructure.tls_enforced_setting())

    socket =
      case Homelab.Infrastructure.recreate_gateway() do
        {:ok, _} ->
          put_flash(socket, :info, "HTTPS enforcement off. The proxy is serving plain HTTP.")

        {:error, reason} ->
          put_flash(
            socket,
            :error,
            "Enforcement cleared, but the proxy could not be recreated (#{inspect(reason)}). " <>
              "It keeps redirecting to HTTPS until it restarts."
          )
      end

    {:noreply, load_section_data(socket, "general")}
  end

  def handle_event("save_sweep_mode", %{"mode" => mode}, socket)
      when mode in ~w(sever_only armed paused) do
    case Settings.set("reconciler_sweep_mode", mode, category: "reconciler") do
      {:ok, _setting} ->
        {:noreply,
         socket
         |> put_flash(:info, "Orphan sweep mode set to #{sweep_mode_label(mode)}.")
         |> load_section_data("infrastructure")}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, Settings.describe_refusal(changeset))}
    end
  end

  def handle_event("save_sweep_mode", _params, socket) do
    {:noreply, put_flash(socket, :error, "Unknown sweep mode.")}
  end

  def handle_event("toggle_catalog", %{"id" => id}, socket) do
    enabled = enabled_catalog_ids()
    updated = if id in enabled, do: List.delete(enabled, id), else: [id | enabled]

    case Settings.set("enabled_catalogs", Jason.encode!(updated)) do
      {:ok, _setting} ->
        {:noreply,
         socket
         |> put_flash(:info, "Catalog sources updated.")
         |> load_section_data("catalog")}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, Settings.describe_refusal(changeset))}
    end
  end

  def handle_event("retry_route_moves", _params, socket) do
    socket =
      case RouteMove.retry_failed() do
        :ok ->
          put_flash(
            socket,
            :info,
            "HIAB is looking again. The running apps that still have to move are moved one at a time."
          )

        {:error, changeset} ->
          put_flash(socket, :error, Settings.describe_refusal(changeset))
      end

    {:noreply, load_section_data(socket, "infrastructure")}
  end

  def handle_event("remove_orphan", %{"id" => id}, socket) do
    socket =
      case Reconciler.remove_orphan(id) do
        :ok ->
          put_flash(socket, :info, "Orphaned container removed.")

        {:error, :not_orphaned} ->
          put_flash(socket, :error, "That container is no longer tracked.")

        {:error, reason} ->
          put_flash(socket, :error, "Could not remove container: #{inspect(reason)}")
      end

    {:noreply, load_section_data(socket, "infrastructure")}
  end

  # The only way to REMOVE a stored credential.
  #
  # Secret fields render a `••••••••` placeholder and never their value, so a blank
  # submission means "unchanged" — which left every token, key and password in
  # `system_settings` permanently, including ones the operator had revoked at the
  # provider and believed were gone from here.
  #
  # Only the keys a Clear button posts are deleted. Any other key, such as base_domain
  # (which the next boot refuses to start without), is refused.
  def handle_event("clear_setting", %{"key" => key}, socket) do
    if key in DnsSection.clearable_settings() do
      Settings.delete(key)

      {:noreply,
       socket
       |> load_section_data(socket.assigns.active_section)
       |> put_flash(:info, "Cleared #{key}.")}
    else
      {:noreply, put_flash(socket, :error, "#{key} can't be cleared here.")}
    end
  end

  def handle_event("update_user_role", %{"user_id" => user_id, "role" => role}, socket) do
    case Accounts.get_user(String.to_integer(user_id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "User not found")}

      user ->
        case Accounts.update_user(user, %{role: String.to_existing_atom(role)}) do
          {:ok, _} ->
            {:noreply,
             socket
             |> load_section_data("users")
             |> put_flash(:info, "User role updated!")}

          # `update_user/2` refuses for reasons the operator has to be told — most
          # importantly that this is the last administrator, which is a deliberate
          # guard rather than a fault. "Failed to update role" made every one of them
          # look like the same broken button, which is the bug class
          # `ChangesetErrors` exists for. Rendering the changeset rather than matching
          # on a particular reason keeps this correct as new validations are added.
          {:error, %Ecto.Changeset{} = changeset} ->
            {:noreply, put_flash(socket, :error, Homelab.ChangesetErrors.to_sentence(changeset))}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to update role")}
        end
    end
  end

  # Role check kept here, not only in the route pipeline, so "re-run setup" stays
  # admin-only regardless of which live_session the view is mounted in.
  defp admin?(socket) do
    match?(%{role: :admin}, socket.assigns[:current_user])
  end

  # Same predicate as `Homelab.Bootstrap`'s: an instance whose auth enforcement can
  # actually be switched back on has both of these.
  defp oidc_configured? do
    present? = fn key -> Settings.get(key) not in [nil, ""] end
    present?.("oidc_issuer") and present?.("oidc_client_id")
  end

  # --- Save bar ----------------------------------------------------------------

  # `settings_rev` keys the section's markup, so bumping it replaces every input with
  # the server's render — the only way to clear a typed secret, which is never echoed.
  defp reset_settings_form(socket) do
    socket
    |> assign(:settings_params, %{})
    |> assign(:swarm_errors, %{})
    |> assign(:base_domain_error, nil)
    |> assign(:acme_email_error, nil)
    |> assign(:settings_rev, (socket.assigns[:settings_rev] || 0) + 1)
  end

  defp assign_changes(socket) do
    changes =
      PendingChanges.changes(settings_groups(socket.assigns), socket.assigns.settings_params)

    assign(socket, :settings_changes, changes)
  end

  defp assign_header(socket),
    do: assign(socket, :header_base_domain, Homelab.Config.base_domain())

  defp hiab_version do
    case Application.spec(:homelab, :vsn) do
      nil -> nil
      vsn -> to_string(vsn)
    end
  end

  # Each group's save puts its own flash. Collect them, so two groups saved in one submit
  # both say so, then put back whatever no group replaced.
  defp note_flash(notes, flash) do
    Enum.reduce([:info, :error], notes, fn kind, notes ->
      case Phoenix.Flash.get(flash, kind) do
        nil -> notes
        message -> Map.update(notes, kind, [message], &(&1 ++ [message]))
      end
    end)
  end

  defp restore_flash(socket, before, notes) do
    Enum.reduce([:info, :error], clear_flash(socket), fn kind, socket ->
      case Map.fetch(notes, kind) do
        {:ok, messages} -> put_flash(socket, kind, messages |> Enum.uniq() |> Enum.join(" "))
        :error -> put_flash_if(socket, kind, Phoenix.Flash.get(before, kind))
      end
    end)
  end

  defp put_flash_if(socket, _kind, nil), do: socket
  defp put_flash_if(socket, kind, message), do: put_flash(socket, kind, message)

  @impl true
  def handle_async(:observability_collected, {:ok, collected}, socket) do
    {:noreply,
     socket
     |> assign(:observability_collected, collected)
     |> schedule_observability_refresh()}
  end

  def handle_async(:observability_collected, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> put_flash(:error, "What the stack collects could not be read: #{inspect(reason)}")
     |> schedule_observability_refresh()}
  end

  def handle_async(:read_replaced_apps, {:exit, {:shutdown, :cancel}}, socket),
    do: {:noreply, socket}

  def handle_async(:read_replaced_apps, result, socket) do
    replacing =
      case result do
        {:ok, {:ok, apps}} -> {:ok, apps}
        {:ok, {:error, reason}} -> {:error, StackLink.describe({:docker_unreachable, reason})}
        {:exit, reason} -> {:error, StackLink.describe(reason)}
      end

    {:noreply, update(socket, :stack_link, &(&1 && %{&1 | replacing: replacing}))}
  end

  def handle_async(:link_stack, {:ok, {:ok, linked}}, socket) do
    %{stack: stack, release: release, problems: problems} = linked

    socket =
      socket
      |> assign(:stack_link, nil)
      |> put_flash(:info, stack_linked(stack, release))
      |> flash_problems(problems)

    if release do
      {:noreply,
       push_navigate(socket, to: ~p"/deployments/#{release.deployment_id}?tab=releases")}
    else
      {:noreply,
       socket
       |> reset_settings_form()
       |> load_section_data("observability")
       |> restart_if_needed()}
    end
  end

  def handle_async(
        :link_stack,
        {:ok, {:error, %Ecto.Changeset{data: %StackLink{}} = changeset}},
        socket
      ),
      do: {:noreply, assign(socket, :stack_link, LinkStack.from_changeset(changeset))}

  def handle_async(:link_stack, {:ok, {:error, reason}}, socket),
    do: {:noreply, stack_not_linked(socket, reason)}

  def handle_async(:link_stack, {:exit, reason}, socket),
    do: {:noreply, stack_not_linked(socket, reason)}

  def handle_async(:look_at_archives, {:ok, _archives}, socket), do: {:noreply, socket}

  def handle_async(:look_at_archives, {:exit, reason}, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       "The backup destination could not be looked at: #{inspect(reason)}"
     )}
  end

  def handle_async(:mail_checked, {:ok, checked}, socket) do
    {:noreply,
     socket
     |> assign(mail_checked: checked, mail_now: DateTime.utc_now())
     |> schedule_mail_tick()}
  end

  def handle_async(:mail_checked, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> put_flash(:error, "The mail server could not be checked: #{inspect(reason)}")
     |> schedule_mail_tick()}
  end

  def handle_async(:mail_accounts, {:ok, accounts}, socket),
    do: {:noreply, assign(socket, :mail_accounts, accounts)}

  def handle_async(:mail_accounts, {:exit, reason}, socket),
    do: {:noreply, assign(socket, :mail_accounts, {:error, reason})}

  def handle_async(:publish_mail_records, result, socket) do
    socket = assign(socket, :mail_publishing?, false)

    {:noreply,
     case result do
       {:ok, :ok} ->
         socket |> put_flash(:info, "The DNS records are published.") |> check_mail()

       {:ok, {:error, reason}} ->
         socket |> put_flash(:error, Stalwart.describe(reason)) |> check_mail()

       {:exit, reason} ->
         put_flash(socket, :error, Stalwart.describe(reason))
     end}
  end

  def handle_async(:remove_mail, {:ok, {:ok, _deployment}}, socket) do
    {:noreply,
     socket
     |> put_flash(:info, "Stalwart is removed. Its mail is still in Storage.")
     |> assign(:mail_removing, nil)
     |> reset_settings_form()
     |> load_section_data("mail")}
  end

  def handle_async(:remove_mail, {:ok, {:error, reason}}, socket),
    do: {:noreply, mail_not_removed(socket, reason)}

  def handle_async(:remove_mail, {:exit, reason}, socket),
    do: {:noreply, mail_not_removed(socket, reason)}

  # A restart ends this process with the rest of HIAB, so an answer is a refusal, or the
  # daemon answering before it stops the container.
  def handle_async(:restart_hiab, {:ok, :ok}, socket), do: {:noreply, socket}

  def handle_async(:restart_hiab, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:restarting?, false)
     |> put_flash(:error, SelfRestart.describe(reason))
     |> load_section_data("observability")}
  end

  def handle_async(:restart_hiab, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:restarting?, false)
     |> put_flash(:error, SelfRestart.describe(reason))}
  end

  @impl true
  def handle_info(
        :refresh_observability,
        %{assigns: %{active_section: "observability"}} = socket
      ) do
    {:noreply,
     socket
     |> assign(:observability, ObservabilitySection.load())
     |> collect_observability()}
  end

  def handle_info(:refresh_observability, socket), do: {:noreply, socket}

  def handle_info(:instance_backup_changed, %{assigns: %{active_section: "backups"}} = socket),
    do: {:noreply, socket |> assign(:homelab_data, HomelabData.load()) |> assign_changes()}

  def handle_info(:instance_backup_changed, socket), do: {:noreply, socket}

  # A release began, moved on or ended, and any release can be what moves an app. One tells
  # of every step it takes, and `RouteMove.status/0` reads every app and container, so what
  # comes soon after a refresh waits for the next one.
  def handle_info(
        {:release_updated, _deployment_id},
        %{assigns: %{active_section: "infrastructure", route_move_refresh: nil}} = socket
      ),
      do: {:noreply, refresh_route_move(socket)}

  def handle_info({:release_updated, _id}, %{assigns: %{route_move_refresh: nil}} = socket),
    do: {:noreply, socket}

  def handle_info({:release_updated, _deployment_id}, socket),
    do: {:noreply, assign(socket, :route_move_refresh, :again)}

  def handle_info(
        :route_move_refreshed,
        %{assigns: %{active_section: "infrastructure", route_move_refresh: :again}} = socket
      ),
      do: {:noreply, refresh_route_move(socket)}

  def handle_info(:route_move_refreshed, socket),
    do: {:noreply, assign(socket, :route_move_refresh, nil)}

  def handle_info(:mail_tick, %{assigns: %{active_section: "mail"}} = socket) do
    now = DateTime.utc_now()

    {:noreply,
     case socket.assigns do
       %{mail_checked: %{at: at}} ->
         if DateTime.diff(now, at) < @mail_check_s,
           do: socket |> assign(:mail_now, now) |> schedule_mail_tick(),
           else: socket |> assign(:mail, MailSection.load()) |> check_mail()

       _not_installed_yet ->
         load_section_data(socket, "mail")
     end}
  end

  def handle_info(:mail_tick, socket), do: {:noreply, socket}

  defp refresh_route_move(socket) do
    Process.send_after(self(), :route_move_refreshed, @route_move_refresh_ms)

    socket
    |> assign(:route_move, RouteMove.status())
    |> assign(:route_move_refresh, :waiting)
  end

  defp settings_groups(%{active_section: section} = assigns), do: groups(section, assigns)

  defp groups("general", a) do
    [
      PendingChanges.group(:general, "general", [
        PendingChanges.value("instance_name", "Instance name", a.instance_name),
        PendingChanges.value("base_domain", "Base domain", a.base_domain),
        PendingChanges.value(
          "wildcard_domains",
          "Additional wildcard certificates",
          a.wildcard_domains
        )
      ])
    ]
  end

  # The client at a provider people sign in to HIAB with is HIAB's to change.
  defp groups("authentication", a) do
    oidc =
      PendingChanges.group(:oidc, "oidc", [
        PendingChanges.value("issuer", "Issuer URL", a.oidc_issuer),
        PendingChanges.value("client_id", "Client ID", a.oidc_client_id),
        PendingChanges.write_only("client_secret", "Client secret")
      ])

    forward_auth =
      PendingChanges.group(:forward_auth, "forward_auth", [
        PendingChanges.value(
          "forward_auth_address",
          "Forward auth address",
          a.forward_auth_address
        )
      ])

    if SignInProvider.active?(a.provider), do: [forward_auth], else: [oidc, forward_auth]
  end

  defp groups("infrastructure", a) do
    swarm =
      case a do
        %{swarm_mode?: true, swarm_state: {:ok, _}} ->
          [
            PendingChanges.group(
              :swarm,
              "swarm",
              for field <- a.swarm_fields do
                PendingChanges.value(
                  field.param,
                  field.label,
                  Map.get(a.swarm_values, field.param)
                )
              end
            )
          ]

        _ ->
          []
      end

    swarm ++
      [
        PendingChanges.group(:network_range, "network_addresses", [
          PendingChanges.required("range", "Network addresses", a.network_range)
        ]),
        PendingChanges.group(:adoption_root, "storage", [
          PendingChanges.required("adoption_root", "Adoption root", a.adoption_root)
        ]),
        PendingChanges.group(:managed_root, "storage", [
          PendingChanges.required("managed_root", "Managed root", a.managed_root)
        ])
      ]
  end

  defp groups("dns", a) do
    [
      PendingChanges.group(:dns, "dns", [
        PendingChanges.value("registrar", "Registrar provider", a.selected_registrar),
        PendingChanges.write_only("cloudflare_api_token", "Cloudflare API token"),
        PendingChanges.value(
          "namecheap_api_user",
          "Namecheap API username",
          a.namecheap_api_user
        ),
        PendingChanges.write_only("namecheap_api_key", "Namecheap API key"),
        PendingChanges.value(
          "namecheap_client_ip",
          "Whitelisted client IP",
          a.namecheap_client_ip
        ),
        PendingChanges.checkbox(
          "namecheap_use_sandbox",
          "Use sandbox API",
          a.namecheap_use_sandbox
        ),
        PendingChanges.value("public_dns_provider", "Public DNS provider", a.selected_public_dns),
        PendingChanges.write_only("acme_dns_api_token", "ACME DNS API token"),
        PendingChanges.value(
          "internal_dns_provider",
          "Internal DNS provider",
          a.selected_internal_dns
        ),
        PendingChanges.value("unifi_host", "Controller URL", a.unifi_host),
        PendingChanges.write_only("unifi_api_key", "UniFi API key"),
        PendingChanges.value("unifi_site", "Site", a.unifi_site),
        PendingChanges.value("unifi_api_version", "API version", a.unifi_api_version),
        PendingChanges.checkbox(
          "unifi_skip_tls_verify",
          "Skip TLS verification",
          a.unifi_skip_tls_verify
        ),
        PendingChanges.value(
          Homelab.Networking.publish_address_setting(),
          "Point records at",
          a.dns_publish_address
        ),
        PendingChanges.value("pihole_url", "Pi-hole URL", a.pihole_url),
        PendingChanges.write_only("pihole_api_key", "Pi-hole API key")
      ]),
      # A group of its own so an address that is refused keeps only itself in the save
      # bar, and never stops the DNS settings beside it from saving. Required: ACME is
      # held back without it, so a blank field is not a way to clear it.
      PendingChanges.group(:acme_email, "dns", [
        PendingChanges.required(
          Homelab.Infrastructure.acme_email_setting(),
          "ACME email",
          a.acme_email
        )
      ])
    ]
  end

  defp groups("registry", a) do
    [
      PendingChanges.group(:self_hosted_registry, "registry", [
        PendingChanges.required("username", "Username", a.registry_username),
        PendingChanges.write_only("password", "Password"),
        PendingChanges.value("host_ip", "Host IP", a.registry_host_ip),
        PendingChanges.checkbox(
          "mirror_enabled",
          "Run the docker.io pull-through mirror",
          to_string(a.registry_mirror_enabled?)
        )
      ])
    ]
  end

  defp groups("registries", a) do
    [
      PendingChanges.group(:ghcr, "registry", [
        PendingChanges.value("ghcr_username", "GitHub username", a.ghcr_username),
        PendingChanges.write_only("ghcr_token", "GitHub PAT")
      ]),
      PendingChanges.group(:ecr, "registry", [
        PendingChanges.write_only("ecr_access_key", "Access key"),
        PendingChanges.write_only("ecr_secret_key", "Secret key"),
        PendingChanges.write_only("ecr_region", "Region")
      ]),
      PendingChanges.group(:docker_hub, "registry", [
        PendingChanges.write_only("docker_hub_token", "Token")
      ])
    ]
  end

  defp groups("backups", a) do
    saved = a.backup_target_form.params

    [
      PendingChanges.group(:backup_target, "target", [
        PendingChanges.value("kind", "Destination", saved["kind"]),
        PendingChanges.value("root", "Backup root", saved["root"]),
        PendingChanges.value("s3_endpoint", "Endpoint", saved["s3_endpoint"]),
        PendingChanges.value("s3_bucket", "Bucket", saved["s3_bucket"]),
        PendingChanges.value("s3_region", "Region", saved["s3_region"]),
        PendingChanges.value("s3_prefix", "Prefix", saved["s3_prefix"]),
        PendingChanges.value("s3_access_key_id", "Access key", saved["s3_access_key_id"]),
        PendingChanges.write_only("s3_secret_access_key", "Secret key"),
        PendingChanges.value("s3_storage_class", "Storage class", saved["s3_storage_class"]),
        PendingChanges.value("compression", "Compression", saved["compression"])
      ]),
      PendingChanges.group(:backup_retention, "retention", [
        PendingChanges.required("keep_daily", "Daily backups kept", a.backup_keep.daily),
        PendingChanges.required("keep_weekly", "Weekly backups kept", a.backup_keep.weekly)
      ]),
      PendingChanges.group(:instance_backup, "instance_backup", [
        PendingChanges.checkbox(
          "enabled",
          "Back up HIAB daily",
          to_string(a.homelab_data.enabled?)
        ),
        PendingChanges.required(
          "time_of_day",
          "Time of the backup of HIAB",
          a.homelab_data.time_of_day
        )
      ])
    ]
  end

  defp groups("observability", %{observability: %{stack: %Stack{} = stack}}) do
    [
      PendingChanges.group(:observability, "observability", [
        PendingChanges.checkbox("enabled", "Send to the stack", to_string(stack.enabled))
      ])
    ]
  end

  defp groups("mail", %{mail_accounts: {:ok, _} = accounts}) do
    [
      PendingChanges.group(:mail, "mail", [
        PendingChanges.required("catch_all", "Catch-all inbox", MailSection.catch_all(accounts))
      ])
    ]
  end

  defp groups(_section, _assigns), do: []

  # One clause per group: the save its own form used to submit to. Each returns
  # `{:error, socket}` when it refused to save.
  defp save_group(
         %{id: :general},
         %{"instance_name" => name, "base_domain" => domain} = general,
         socket
       ) do
    wildcard = Map.get(general, "wildcard_domains", "")

    # Every route, the registry and the wildcard certificate are built from this, so it is
    # stored the way `Hostname` normalizes it, and a value that is not a hostname is
    # refused rather than saved.
    if Hostname.valid?(domain) do
      domain = Hostname.normalize(domain)

      changes = [
        {"instance_name", name},
        {"base_domain", domain},
        {"wildcard_domains", wildcard}
      ]

      with :ok <- put_group(changes, socket) do
        {:ok,
         socket
         |> assign(:instance_name, name)
         |> assign(:base_domain, domain)
         |> assign(:wildcard_domains, wildcard)
         |> assign(:base_domain_error, nil)
         |> put_flash(:info, "General settings saved!")}
      end
    else
      {:error,
       socket
       |> assign(
         :base_domain_error,
         "Enter a hostname with at least two labels, such as lab.example.com."
       )
       |> put_flash(:error, "Nothing was changed — the base domain is not a hostname.")}
    end
  end

  # Saving an issuer + client id turns OIDC enforcement on for every route. If the issuer
  # is unreachable or wrong, the operator is locked out of the very page that would fix
  # it (fail-open only reaches break-glass when break-glass is armed; otherwise it is a
  # 503). So discovery is VERIFIED before the settings are written -- a configuration that
  # cannot work is refused rather than persisted.
  defp save_group(%{id: :oidc}, params, socket) do
    issuer = String.trim(params["issuer"] || "")
    client_id = String.trim(params["client_id"] || "")
    secret = params["client_secret"] || ""

    case verify_issuer(issuer) do
      {:error, check} ->
        {:error,
         socket
         |> assign(:oidc_check, check)
         |> put_flash(:error, "Not saved — the provider could not be verified.")}

      {:ok, named} ->
        # Blank means "keep the existing one" -- the form never renders the stored secret
        # back, so an empty field is the normal state of an edit that isn't rotating it.
        secret =
          if secret == "",
            do: [],
            else: [{"oidc_client_secret", secret, category: "auth", encrypt: true}]

        known = if named, do: [KnownIssuer.change(issuer, named)], else: []

        changes =
          [
            {"oidc_issuer", issuer, category: "auth"},
            {"oidc_client_id", client_id, category: "auth"}
          ] ++ known ++ secret

        with :ok <- put_group(changes, socket) do
          {:ok,
           socket
           |> load_section_data("authentication")
           |> assign(:oidc_check, %{
             ok?: true,
             message: "Discovery succeeded. OIDC is configured."
           })
           |> put_flash(:info, "OIDC settings saved.")}
        end
    end
  end

  # A group of its own, not part of the OIDC save: that save refuses to persist anything
  # when discovery fails, and the forward-auth endpoint is a different component from the
  # issuer. Bundling them would make an unreachable OIDC provider block a change to the
  # proxy address — including the change that fixes it.
  defp save_group(%{id: :forward_auth}, params, socket) do
    with :ok <- put_group(setting_change(params, "forward_auth_address"), socket) do
      {:ok,
       socket
       |> load_section_data("authentication")
       |> put_flash(:info, "Forward-auth endpoint saved.")}
    end
  end

  defp save_group(%{id: :swarm}, params, socket) do
    case SwarmSettings.update(params) do
      {:ok, state} ->
        {:ok,
         socket
         |> assign(:swarm_state, {:ok, state})
         |> assign(:swarm_values, state.values)
         |> assign(:swarm_errors, %{})
         |> put_flash(:info, "Swarm cluster settings saved.")}

      # Field errors come back as a map keyed by field. What the user typed stays on
      # screen next to the error, because a failed group keeps its submitted params.
      {:error, errors} when is_map(errors) ->
        {:error,
         socket
         |> assign(:swarm_errors, errors)
         |> put_flash(:error, "Nothing was changed — check the highlighted fields.")}

      {:error, reason} ->
        {:error,
         socket
         |> assign(:swarm_errors, %{})
         |> put_flash(
           :error,
           "Could not update the swarm: #{InfrastructureSection.swarm_error_message(reason)}"
         )}
    end
  end

  # Refused while HIAB cannot restart, which is what the change waits for.
  defp save_group(%{id: :observability}, %{"enabled" => enabled}, socket) do
    {change, saved} =
      if enabled == "true",
        do: {&Stacks.enable/0, "HIAB uses the observability stack."},
        else: {&Stacks.disable/0, "HIAB stopped using the observability stack."}

    with {:possible, :ok} <- {:possible, restart_possible()},
         :ok <- change.() do
      {:ok,
       socket
       |> put_flash(:info, saved)
       |> load_section_data("observability")
       |> restart_if_needed()}
    else
      {:possible, {:error, reason}} ->
        {:error, put_flash(socket, :error, "Nothing was changed. " <> stack_error(reason))}

      {:error, reason} ->
        {:ok,
         socket
         |> put_flash(:error, "Saved, but not all of it worked. " <> stack_error(reason))
         |> load_section_data("observability")}
    end
  end

  defp save_group(%{id: :network_range}, params, socket) do
    case NetworkRange.put(params["range"]) do
      :ok ->
        {:ok,
         socket
         |> put_flash(:info, "Networks made from now on get addresses in the new range.")
         |> load_section_data("infrastructure")}

      {:error, message} ->
        {:error, put_flash(socket, :error, message)}
    end
  end

  defp save_group(%{id: :mail}, %{"catch_all" => address}, socket) do
    %{mail: %{server: server}, mail_accounts: {:ok, accounts}} = socket.assigns

    with {:known, true} <- {:known, address in accounts.addresses},
         :ok <- Stalwart.Accounts.put_catch_all(server, address) do
      {:ok,
       socket
       |> assign(:mail_accounts, {:ok, %{accounts | catch_all: address}})
       |> put_flash(:info, "#{address} gets the mail that no other account does.")}
    else
      {:known, false} ->
        {:error, put_flash(socket, :error, "Stalwart has no account #{address}.")}

      {:error, reason} ->
        {:error, put_flash(socket, :error, "Nothing was changed. " <> Stalwart.describe(reason))}
    end
  end

  # The adoption root is compared against the HOST paths Docker reports for bind mounts,
  # and the managed root is where adopted bytes land on the host, so each must be an
  # absolute host path. The default, System.user_home(), resolves to /root inside this
  # container -- a path no host bind will ever start with.
  defp save_group(%{id: :adoption_root}, params, socket),
    do: save_storage_root("adoption_root", "adoption root", params, socket)

  defp save_group(%{id: :managed_root}, params, socket),
    do: save_storage_root("managed_root", "managed root", params, socket)

  defp save_group(%{id: :dns}, params, socket) do
    # Secrets: the field renders a `••••••••` placeholder and never the value, so a blank
    # submission cannot be told apart from "leave it alone" — it means unchanged. The
    # "Clear" affordance next to each one is how you actually remove a credential.
    secrets =
      Enum.flat_map(
        ~w(cloudflare_api_token acme_dns_api_token unifi_api_key pihole_api_key namecheap_api_key),
        &secret_change(params, &1)
      )

    # Everything else renders its current value back into the form, so a blank IS a
    # deliberate clear. Every one of these used to be `if value != "", do: set` — which
    # made the "None" option on all three provider selects do nothing at all, with a
    # "DNS settings saved!" flash and the old provider back in the box on re-render.
    # There was no other way to stop the platform writing records at Cloudflare.
    values =
      Enum.flat_map(
        [
          "registrar",
          "public_dns_provider",
          "internal_dns_provider",
          "unifi_host",
          "unifi_site",
          "unifi_api_version",
          "pihole_url",
          Homelab.Networking.publish_address_setting(),
          "namecheap_api_user",
          "namecheap_client_ip"
        ],
        &setting_change(params, &1)
      )

    checkboxes =
      Enum.flat_map(
        ["unifi_skip_tls_verify", "namecheap_use_sandbox"],
        &checkbox_change(params, &1)
      )

    with :ok <- put_group(secrets ++ values ++ checkboxes, socket) do
      {:ok,
       socket
       |> load_section_data("dns")
       |> put_flash(:info, "DNS settings saved!")}
    end
  end

  # Takes effect on the gateway's next ensure: the address is a new Traefik flag, so the
  # drift check recreates the proxy with it.
  defp save_group(%{id: :acme_email}, params, socket) do
    key = Homelab.Infrastructure.acme_email_setting()

    case Homelab.Infrastructure.put_acme_email(params[key] || "") do
      {:ok, _email} ->
        {:ok,
         socket
         |> assign(:acme_email_error, nil)
         |> load_section_data("dns")
         |> put_flash(:info, "ACME email saved.")}

      {:error, :invalid_email} ->
        {:error,
         socket
         |> assign(:acme_email_error, "Enter one email address, such as you@example.com.")
         |> put_flash(:error, "The ACME email was not saved — it is not an email address.")}

      {:error, reason} ->
        {:error,
         socket
         |> assign(:acme_email_error, nil)
         |> put_flash(:error, "The ACME email was not saved: #{inspect(reason)}")}
    end
  end

  # The username is required by the registry's htpasswd, so a blank one is never written.
  # A blank host IP is a choice: the operator creates the registry's A records themselves.
  defp save_group(%{id: :self_hosted_registry}, params, socket) do
    with :ok <- save_registry_credentials(params),
         :ok <- save_registry_host_ip(params),
         :ok <- save_registry_mirror(params["mirror_enabled"]) do
      {:ok,
       socket
       |> load_section_data("registry")
       |> put_flash(:info, "Registry settings saved.")}
    else
      {:error, message} ->
        {:error,
         socket
         |> load_section_data("registry")
         |> put_flash(:error, message)}
    end
  end

  # A blank GitHub username is a choice: pulls then authenticate as "token", which GHCR
  # accepts with a PAT (`Registries.GHCR.pull_auth_config/0`).
  defp save_group(%{id: :ghcr}, registry_params, socket) do
    changes =
      secret_change(registry_params, "ghcr_token") ++
        setting_change(registry_params, "ghcr_username")

    with :ok <- put_group(changes, socket), do: registry_saved(socket)
  end

  defp save_group(%{id: :ecr}, registry_params, socket) do
    region = registry_params["ecr_region"] || ""

    changes =
      secret_change(registry_params, "ecr_access_key") ++
        secret_change(registry_params, "ecr_secret_key") ++
        if(region != "", do: [{"ecr_region", region}], else: [])

    with :ok <- put_group(changes, socket), do: registry_saved(socket)
  end

  defp save_group(%{id: :docker_hub}, registry_params, socket) do
    with :ok <- put_group(secret_change(registry_params, "docker_hub_token"), socket),
         do: registry_saved(socket)
  end

  # An unusable destination is still written; the flash says what it is missing.
  defp save_group(%{id: :backup_target}, params, socket) do
    keys = TargetConfig.settings_keys()
    kind = params["kind"]

    destination =
      case kind do
        "local_disk" ->
          [{keys.root, String.trim(params["root"] || ""), category: "backups"}]

        "s3" ->
          s3_changes(keys.s3, params)
      end

    changes = [
      {keys.kind, kind, category: "backups"},
      {keys.compression, params["compression"] || "gzip", category: "backups"} | destination
    ]

    with :ok <- put_group(changes, socket) do
      backup_target_saved(socket)
    end
  end

  # Both counts are written together or not at all; a value retention can't use is
  # refused with what it must be.
  defp save_group(%{id: :backup_retention}, params, socket) do
    keys = Retention.settings_keys()

    with {:ok, daily} <- parse_keep(:daily, "Daily backups kept", params["keep_daily"]),
         {:ok, weekly} <- parse_keep(:weekly, "Weekly backups kept", params["keep_weekly"]),
         :ok <-
           put_group(
             [
               {keys.daily, Integer.to_string(daily), category: "backups"},
               {keys.weekly, Integer.to_string(weekly), category: "backups"}
             ],
             socket
           ) do
      {:ok,
       socket
       |> assign(:backup_keep, Retention.keep_counts())
       |> put_flash(:info, "Retention keeps #{daily} daily and #{weekly} weekly backups.")}
    else
      {:error, %Phoenix.LiveView.Socket{} = socket} -> {:error, socket}
      {:error, message} -> {:error, put_flash(socket, :error, "Nothing was saved. " <> message)}
    end
  end

  defp save_group(%{id: :instance_backup}, params, socket) do
    # A time that was cleared is not a change, so the saved one stays.
    attrs = Map.reject(params, fn {_name, value} -> value == "" end)

    case Instance.put_schedule(attrs) do
      {:ok, schedule} ->
        message =
          if schedule.enabled,
            do: "HIAB backs itself up daily.",
            else: "Daily backups of HIAB are off."

        {:ok, socket |> assign(:homelab_data, HomelabData.load()) |> put_flash(:info, message)}

      {:error, changeset} ->
        message = Homelab.ChangesetErrors.to_sentence(changeset)
        {:error, put_flash(socket, :error, "The schedule was not saved: #{message}")}
    end
  end

  defp parse_keep(kind, label, value) when is_binary(value) do
    case Retention.parse_count(kind, value) do
      {:ok, count} -> {:ok, count}
      {:error, reason} -> {:error, "#{label} #{reason}."}
    end
  end

  defp parse_keep(_kind, label, _value), do: {:error, "#{label} is missing."}

  defp backup_target_saved(socket) do
    result = Destination.accept_new()
    :ok = Backups.announce_destination_change()

    socket =
      socket
      |> assign_backup_target()
      |> assign(:homelab_data, HomelabData.load())
      |> look_at_archives()

    case result do
      {:ok, module, _config} ->
        {:ok, put_flash(socket, :info, "Backups will be written to #{module.display_name()}.")}

      {:error, reason} ->
        {:ok, put_flash(socket, :error, target_error_message(reason))}
    end
  end

  # The running registry checks pushes and pulls against the htpasswd file it was created
  # with, so while it is enabled a credential change re-provisions it with the new pair
  # first, and the pair is written only when that worked. While it is disabled only the
  # settings are written, and `enable_registry` provisions with them.
  defp save_registry_credentials(params) do
    saved = {Settings.get("registry_username"), Settings.get("registry_password")}

    wanted = {
      non_blank(String.trim(params["username"] || ""), elem(saved, 0)),
      non_blank(params["password"] || "", elem(saved, 1))
    }

    reprovision? = wanted != saved and Settings.get("registry_enabled") == "true"
    result = if reprovision?, do: reprovision_registry(wanted), else: :ok

    with :ok <- result do
      {username, password} = wanted

      changes =
        if(username != elem(saved, 0), do: [{"registry_username", username}], else: []) ++
          if password != elem(saved, 1),
            do: [{"registry_password", password, encrypt: true}],
            else: []

      case Settings.put_all(changes) do
        :ok -> :ok
        {:error, changeset} -> {:error, credentials_refused(reprovision?, changeset)}
      end
    end
  end

  defp provision_registry(socket) do
    case Homelab.Infrastructure.Registry.ensure_registry() do
      {:ok, _} ->
        if Settings.get("registry_mirror_enabled") == "true" do
          _ = Homelab.Infrastructure.Registry.ensure_registry_proxy()
        end

        put_flash(socket, :info, "Registry provisioned. It may take a moment for TLS to issue.")

      {:error, :missing_credentials} ->
        registry_not_enabled(socket, "Set a username and password before enabling the registry.")

      {:error, reason} ->
        registry_not_enabled(socket, "Failed to provision registry: #{inspect(reason)}")
    end
  end

  # Puts back the "false" `enable_registry` overwrote, and says so when that is refused.
  defp registry_not_enabled(socket, message) do
    case Settings.set("registry_enabled", "false") do
      {:ok, _setting} ->
        put_flash(socket, :error, message)

      {:error, changeset} ->
        put_flash(
          socket,
          :error,
          message <>
            " The registry is still recorded as enabled. " <>
            Settings.describe_refusal(changeset)
        )
    end
  end

  defp credentials_refused(true = _reprovisioned?, changeset) do
    "The registry was re-provisioned with the new credentials, but they were not saved, " <>
      "so the saved ones no longer work against it. " <> Settings.describe_refusal(changeset)
  end

  defp credentials_refused(false, changeset),
    do: "The credentials were not saved. " <> Settings.describe_refusal(changeset)

  defp save_registry_host_ip(params) do
    case Settings.put_all(setting_change(params, "host_ip", "registry_host_ip")) do
      :ok ->
        :ok

      {:error, changeset} ->
        {:error, "The host IP was not saved. " <> Settings.describe_refusal(changeset)}
    end
  end

  defp non_blank("", saved), do: saved
  defp non_blank(value, _saved), do: value

  defp reprovision_registry(credentials) do
    case Homelab.Infrastructure.Registry.ensure_registry(credentials) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error,
         "The registry could not be re-provisioned with the new credentials, so they were " <>
           "not saved: #{inspect(reason)}"}
    end
  end

  # While the registry is enabled the switch starts or removes the mirror container, so
  # the setting never says something the host is not doing; a failure leaves the setting
  # as it was. While it is disabled only the setting is written, and `enable_registry`
  # starts the mirror with the registry.
  defp save_registry_mirror(nil), do: :ok

  defp save_registry_mirror(wanted) when wanted in ["true", "false"] do
    running? = Settings.get("registry_enabled") == "true"
    changed? = wanted != Settings.get("registry_mirror_enabled", "false")

    switched? = running? and changed?

    result =
      cond do
        not switched? -> :ok
        wanted == "true" -> start_registry_mirror()
        true -> remove_registry_mirror()
      end

    with :ok <- result do
      case Settings.set("registry_mirror_enabled", wanted) do
        {:ok, _setting} -> :ok
        {:error, changeset} -> {:error, mirror_refused(switched?, wanted, changeset)}
      end
    end
  end

  defp mirror_refused(true = _switched?, wanted, changeset) do
    done = if wanted == "true", do: "started", else: "removed"

    "The mirror was #{done}, but the setting still says otherwise. " <>
      Settings.describe_refusal(changeset)
  end

  defp mirror_refused(false, _wanted, changeset),
    do: "The mirror setting was not saved. " <> Settings.describe_refusal(changeset)

  defp start_registry_mirror do
    case Homelab.Infrastructure.Registry.ensure_registry_proxy() do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error, "The mirror could not be started, so it is still off: #{inspect(reason)}"}
    end
  end

  defp remove_registry_mirror do
    case Homelab.Infrastructure.Registry.remove_proxy() do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "The mirror could not be removed, so it is still on: #{inspect(reason)}"}
    end
  end

  defp registry_saved(socket) do
    {:ok,
     socket
     |> load_section_data("registries")
     |> put_flash(:info, "Registry settings saved!")}
  end

  # Takes effect at once: the roots are read from the cached setting first, which set/3
  # updates, and only then from HOMELAB_ADOPTION_ROOT / HOMELAB_MANAGED_ROOT. A blank root
  # is left as it is.
  defp save_storage_root(key, name, params, socket) do
    root = String.trim(params[key] || "")

    cond do
      root == "" ->
        {:ok, storage_roots_saved(socket)}

      String.starts_with?(root, "/") ->
        with :ok <- put_group([{key, root, category: "infrastructure"}], socket),
             do: {:ok, storage_roots_saved(socket)}

      true ->
        {:error, put_flash(socket, :error, "The #{name} must be an absolute host path.")}
    end
  end

  defp storage_roots_saved(socket) do
    socket
    |> put_flash(:info, "Storage roots updated.")
    |> load_section_data("infrastructure")
  end

  # --- Section data ------------------------------------------------------------

  defp load_section_data(socket, section) do
    socket
    |> load_section(section)
    |> assign_changes()
  end

  # The fields show what is in effect with the provider there is now.
  defp reload_provider(%{assigns: %{active_section: "authentication"}} = socket),
    do: socket |> reset_settings_form() |> load_section_data("authentication")

  defp reload_provider(socket), do: socket

  defp load_section(socket, "general") do
    params = %{
      "instance_name" => Settings.get("instance_name", ""),
      "base_domain" => Settings.get("base_domain", ""),
      "wildcard_domains" => Settings.get("wildcard_domains", "")
    }

    assign(socket, :instance_name, params["instance_name"])
    |> assign(:base_domain, params["base_domain"])
    |> assign(:wildcard_domains, params["wildcard_domains"])
    |> assign(:general_form, to_form(params, as: :general))
    |> assign(:tls_enforced?, Homelab.Infrastructure.tls_enforced?())
  end

  defp load_section(socket, "authentication") do
    assign(socket, :oidc_issuer, Settings.get("oidc_issuer", ""))
    |> assign(:oidc_client_id, Settings.get("oidc_client_id", ""))
    |> assign(
      :oidc_client_secret_placeholder,
      if(Settings.get("oidc_client_secret"), do: "••••••••", else: "")
    )
    |> assign(:oidc_redirect_uri, oidc_redirect_uri())
    |> assign(:forward_auth_address, Homelab.Config.forward_auth_address())
    |> assign_new(:oidc_check, fn -> nil end)
    |> ProviderSection.load()
  end

  defp load_section(socket, "infrastructure") do
    socket_path = DockerClient.socket_path()

    version_info =
      case DockerClient.get("/version") do
        {:ok, body} -> {:ok, body}
        {:error, reason} -> {:error, reason}
      end

    # An orchestrator that cannot be resolved is shown beside the choices with no choice
    # pressed, so picking one records it.
    {current_id, orchestrator_error} =
      case Homelab.Config.fetch_orchestrator() do
        {:ok, module} -> {driver_id(module), nil}
        {:error, reason} -> {nil, reason}
      end

    current_gateway_id = driver_id(Homelab.Config.gateway())

    # The cluster panel follows the *selected* orchestrator, not the daemon: if the
    # operator has chosen Swarm we owe them the Swarm levers even when the daemon
    # says it is not in a swarm — that mismatch is itself the thing to show them.
    swarm_mode? = current_id == DockerSwarm.driver_id()

    socket =
      assign(socket, :docker_socket_path, socket_path)
      |> assign(:docker_version_info, version_info)
      |> assign(:orchestrators, Homelab.Config.orchestrators())
      |> assign(:selected_orchestrator, current_id)
      |> assign(:orchestrator_error, orchestrator_error)
      |> assign(:gateways, Homelab.Config.gateways())
      |> assign(:selected_gateway, current_gateway_id)
      |> assign(:adoption_root, resolved_root(AdoptionPolicy.fetch_adoption_root()))
      |> assign(:managed_root, resolved_root(PermanentHome.fetch_managed_root()))
      |> assign(:swarm_mode?, swarm_mode?)
      |> assign(:swarm_fields, SwarmSettings.fields())
      |> assign(:route_move, RouteMove.status())
      |> assign(:network_range, NetworkRange.get())
      |> assign(:network_range_refusal, NetworkRange.refusal())
      |> assign(:sweep_mode, Settings.get("reconciler_sweep_mode", "sever_only"))
      |> assign(:orphans, Reconciler.list_orphans())

    if swarm_mode? do
      swarm_state = SwarmSettings.load()

      values =
        case swarm_state do
          {:ok, state} -> state.values
          _ -> %{}
        end

      socket
      |> assign(:swarm_state, swarm_state)
      |> assign(:swarm_values, values)
    else
      socket
      |> assign(:daemon_facts, DaemonFacts.load())
      |> assign(:network_range_untrusted, NetworkRange.untrusted())
    end
  end

  defp load_section(socket, "dns") do
    socket
    |> assign(:cloudflare_token_set?, Settings.get("cloudflare_api_token") != nil)
    |> assign(:acme_token_set?, Settings.get("acme_dns_api_token") != nil)
    |> assign(:acme_token_source, acme_token_source())
    |> assign(:acme_email, Homelab.Infrastructure.acme_email() || "")
    |> assign(:selected_registrar, Settings.get("registrar"))
    |> assign(:selected_public_dns, Settings.get("public_dns_provider"))
    |> assign(:selected_internal_dns, Settings.get("internal_dns_provider"))
    |> assign(:unifi_host, Settings.get("unifi_host", ""))
    |> assign(:unifi_api_key_set?, Settings.get("unifi_api_key") != nil)
    |> assign(:unifi_site, Settings.get("unifi_site", "default"))
    |> assign(:unifi_api_version, Settings.get("unifi_api_version", "auto"))
    |> assign(:unifi_skip_tls_verify, Settings.get("unifi_skip_tls_verify", "false"))
    |> assign(:host_addresses, Homelab.Networking.host_addresses())
    |> assign(
      :dns_publish_address,
      Settings.get(Homelab.Networking.publish_address_setting(), "")
    )
    |> assign(:detected_publish_address, Homelab.Networking.host_ip())
    |> assign(:pihole_url, Settings.get("pihole_url", ""))
    |> assign(:pihole_api_key_set?, Settings.get("pihole_api_key") != nil)
    |> assign(:namecheap_api_user, Settings.get("namecheap_api_user", ""))
    |> assign(:namecheap_api_key_set?, Settings.get("namecheap_api_key") != nil)
    |> assign(:namecheap_client_ip, Settings.get("namecheap_client_ip", ""))
    |> assign(:namecheap_use_sandbox, Settings.get("namecheap_use_sandbox", "false"))
    |> assign(:registrar_options, Homelab.Config.registrars())
    |> assign(:dns_provider_options, Homelab.Config.dns_providers())
  end

  defp load_section(socket, "registries") do
    socket
    |> assign(:ghcr_token_set?, Settings.get("ghcr_token") != nil)
    |> assign(:ghcr_username, Settings.get("ghcr_username") || "")
    |> assign(:ecr_configured?, Settings.get("ecr_access_key") != nil)
    |> assign(:docker_hub_token_set?, Settings.get("docker_hub_token") != nil)
  end

  defp load_section(socket, "registry") do
    base_domain = Homelab.Config.base_domain()

    assign(socket, :registry_enabled?, Settings.get("registry_enabled") == "true")
    |> assign(:registry_state, Homelab.Infrastructure.Registry.status())
    |> assign(:registry_username, Settings.get("registry_username", ""))
    |> assign(:registry_password_set?, Settings.get("registry_password") != nil)
    |> assign(:registry_mirror_enabled?, Settings.get("registry_mirror_enabled") == "true")
    |> assign(:registry_host_ip, Settings.get("registry_host_ip", ""))
    |> assign(:registry_host, "registry.#{base_domain}")
    |> assign(:registry_mirror_host, "proxy-registry.#{base_domain}")
  end

  defp load_section(socket, "import") do
    socket
    |> assign(:adoption_root, resolved_root(AdoptionPolicy.fetch_adoption_root()))
    |> assign(:managed_root, resolved_root(PermanentHome.fetch_managed_root()))
    # Deployments left behind by an orchestrator switch. Distinct from discovery: these are
    # already managed, their data is already plane-owned, and there is nothing to migrate
    # but the workload itself. See `Homelab.Deployments.Reclaim`.
    |> assign_stranded(Reclaim.stranded())
    # Adopted deployments that never finished — :pending with no external_id. READ-ONLY:
    # they are the residue of failed imports (including the ones the inert space selector
    # left in the wrong space), and the platform cannot tell damage from a deliberate
    # choice, so it shows them and never touches them.
    |> assign(:incomplete_imports, Adoption.incomplete_imports())
    |> assign_new(:adoption_total, fn -> nil end)
    |> assign_new(:import_existing, fn -> %{} end)
    |> assign_new(:import_services, fn -> nil end)
    |> assign_new(:import_selected, fn -> MapSet.new() end)
    |> assign_new(:import_plan, fn -> nil end)
    |> assign_new(:import_error, fn -> nil end)
    |> assign_new(:import_result, fn -> nil end)
    |> assign_new(:import_strategy, fn -> :migrate end)
    |> assign_new(:import_tenant_id, fn ->
      case socket.assigns.tenants do
        [%{id: id} | _] -> id
        _ -> nil
      end
    end)
  end

  defp load_section(socket, "users") do
    assign(socket, :users, Accounts.list_users())
  end

  defp load_section(socket, "catalog") do
    all =
      Enum.map(Homelab.Config.all_application_catalogs(), fn mod ->
        %{id: mod.driver_id(), name: mod.display_name(), description: mod.description()}
      end)

    socket
    |> assign(:all_catalogs, all)
    |> assign(:enabled_catalogs, enabled_catalog_ids())
  end

  # The key is never revealed by simply opening the page — `revealed_recovery_key` is
  # reset on every visit, so it takes a deliberate click each time.
  defp load_section(socket, "backups") do
    socket
    |> assign_recovery_key()
    |> assign(:backup_keep, Retention.keep_counts())
    |> assign(:homelab_data, HomelabData.load())
    |> assign_backup_target()
    |> look_at_archives()
  end

  defp load_section(socket, "observability") do
    socket
    |> assign(:observability, ObservabilitySection.load())
    |> assign_new(:observability_collected, fn -> nil end)
    |> assign(:confirm_unlink?, false)
    |> assign_new(:stack_link, fn -> nil end)
    |> assign_new(:restarting?, fn -> false end)
    |> collect_observability()
  end

  defp load_section(socket, "mail") do
    socket
    |> assign(:mail, MailSection.load())
    |> assign(mail_checked: nil, mail_accounts: nil, mail_now: DateTime.utc_now())
    |> assign(:mail_revealed, MapSet.new())
    |> assign_new(:mail_publishing?, fn -> false end)
    |> assign_new(:mail_removing, fn -> nil end)
    |> check_mail()
    |> read_mail_accounts()
  end

  defp load_section(socket, _), do: socket

  # -- the mail server --

  # Docker and the DNS provider are asked in a task, and again while the section is open.
  defp check_mail(socket) do
    case installed_mail(socket) do
      nil -> schedule_mail_tick(socket)
      server -> start_async(socket, :mail_checked, fn -> MailSection.checked(server) end)
    end
  end

  # Asking Stalwart takes a container of its CLI, so it is done once.
  defp read_mail_accounts(socket) do
    case installed_mail(socket) do
      nil -> socket
      server -> start_async(socket, :mail_accounts, fn -> mail_accounts(server) end)
    end
  end

  defp mail_accounts(server), do: to_the_end(fn -> Stalwart.Accounts.read(server) end)

  # Closing the page ends its own tasks where they are, with what they had yet to remove.
  defp to_the_end(fun) do
    Homelab.Workers.TaskSupervisor
    |> Task.Supervisor.async_nolink(fun)
    |> Task.await(:infinity)
  end

  # The server, once its install has given it a certificate.
  defp installed_mail(%{assigns: %{mail: %{server: server}}}),
    do: if(server && server.certificate_expires_at, do: server)

  defp schedule_mail_tick(socket) do
    if timer = socket.assigns[:mail_timer], do: Process.cancel_timer(timer)
    timer = if connected?(socket), do: Process.send_after(self(), :mail_tick, @mail_tick_ms)
    assign(socket, :mail_timer, timer)
  end

  defp mail_not_removed(socket, reason) do
    socket
    |> put_flash(:error, "Stalwart was not removed. " <> Stalwart.describe(reason))
    |> assign(:mail_removing, nil)
    |> load_section_data("mail")
  end

  # -- the observability stack --

  # It outlives the page: stopped halfway, it would leave apps nothing deploys.
  defp link_stack(socket, %{link: link, params: params} = state) do
    user = socket.assigns.current_user

    socket
    |> assign(:stack_link, %{state | linking?: true, error: nil})
    |> start_async(:link_stack, fn ->
      Homelab.Workers.TaskSupervisor
      |> Task.Supervisor.async_nolink(fn -> StackLink.run(link, params, user) end)
      |> Task.await(:infinity)
    end)
  end

  defp stack_not_linked(socket, reason) do
    error = StackLink.describe(reason)

    assign(socket, :stack_link, %{
      socket.assigns.stack_link
      | linking?: false,
        replacing: nil,
        error: error
    })
  end

  defp stack_linked(stack, nil), do: "The stack in #{stack.tenant.name} is linked."

  defp stack_linked(stack, _release) do
    "Linking the stack in #{stack.tenant.name}. When it is done, restart HIAB in " <>
      "Settings › Observability to send to it."
  end

  defp flash_problems(socket, []), do: socket

  defp flash_problems(socket, problems) do
    put_flash(
      socket,
      :error,
      "The stack is linked, but not all of the one before it was let go. " <>
        stack_error(problems)
    )
  end

  # What the daemon and the stack say is read in a task: either can take seconds to answer,
  # or not to. It is read again some time after it has answered, while the section is open.
  defp collect_observability(socket) do
    case socket.assigns.observability.stack do
      %Stack{enabled: true} = stack ->
        start_async(socket, :observability_collected, fn ->
          ObservabilitySection.collected(stack)
        end)

      _ ->
        schedule_observability_refresh(socket)
    end
  end

  defp schedule_observability_refresh(socket) do
    if timer = socket.assigns[:observability_timer], do: Process.cancel_timer(timer)

    timer =
      if connected?(socket),
        do: Process.send_after(self(), :refresh_observability, @observability_refresh_ms)

    assign(socket, :observability_timer, timer)
  end

  # Outside a container a change still applies once somebody restarts HIAB.
  defp restart_possible do
    case SelfRestart.check() do
      {:error, {:busy, _}} = busy -> busy
      _ -> :ok
    end
  end

  defp restart_if_needed(%{assigns: %{observability: %{restart?: true, restart: :ok}}} = socket),
    do: restart_hiab(socket)

  defp restart_if_needed(socket), do: socket

  defp restart_hiab(socket) do
    socket
    |> assign(:restarting?, true)
    |> start_async(:restart_hiab, &SelfRestart.run/0)
  end

  defp stack_error(:no_stack), do: "There is no observability stack any more."
  defp stack_error({:busy, _} = reason), do: SelfRestart.describe(reason)
  defp stack_error(reasons) when is_list(reasons), do: Enum.map_join(reasons, " ", &inspect/1)
  defp stack_error(reason), do: inspect(reason)

  # Whether the switch as the form shows it makes HIAB restart once it is saved.
  defp restarts_hiab?(%{active_section: "observability", observability: state} = assigns) do
    case state do
      %{stack: %Stack{} = stack, restart: :ok} ->
        enabled? = observability_enabled(assigns) == "true"
        Stacks.next_config(%{stack | enabled: enabled?}) != Observability.current()

      _ ->
        false
    end
  end

  defp restarts_hiab?(_assigns), do: false

  defp observability_enabled(%{observability: %{stack: nil}}), do: "false"

  defp observability_enabled(assigns),
    do: checkbox_shown(assigns.settings_params, settings_groups(assigns), "enabled")

  # A daemon that could not say which deployments are stranded is shown as that, never as
  # an empty list.
  defp assign_stranded(socket, {:ok, stranded}),
    do: assign(socket, stranded: stranded, stranded_error: nil)

  defp assign_stranded(socket, {:error, reason}),
    do: assign(socket, stranded: [], stranded_error: inspect(reason))

  # The driver a configured module names, or nil when none is configured or the module
  # does not declare one.
  defp driver_id(module) do
    if module && function_exported?(module, :driver_id, 0), do: module.driver_id(), else: nil
  end

  # The destination can take minutes to answer. What the look changes is announced, as
  # `:instance_backup_changed`.
  defp look_at_archives(socket), do: start_async(socket, :look_at_archives, &Inventory.look/0)

  defp assign_backup_target(socket) do
    keys = TargetConfig.settings_keys()

    socket
    |> assign(:backup_target_status, Destination.for_writing())
    |> assign(
      :backup_target_form,
      to_form(
        %{
          "kind" => setting_or(keys.kind, "local_disk"),
          "compression" => setting_or(keys.compression, "gzip"),
          "root" => setting_or(keys.root, ""),
          "s3_endpoint" => setting_or(keys.s3.endpoint, ""),
          "s3_bucket" => setting_or(keys.s3.bucket, ""),
          "s3_region" => setting_or(keys.s3.region, ""),
          "s3_prefix" => setting_or(keys.s3.prefix, ""),
          "s3_access_key_id" => setting_or(keys.s3.access_key_id, ""),
          # Never echoed back — a rendered secret is a secret in the page source.
          "s3_secret_access_key" => "",
          "s3_storage_class" => setting_or(keys.s3.storage_class, "")
        },
        as: :target
      )
    )
  end

  defp setting_or(key, default), do: Settings.get(key) || default

  defp s3_changes(keys, params) do
    values =
      for {key, param} <- [
            {keys.endpoint, "s3_endpoint"},
            {keys.bucket, "s3_bucket"},
            {keys.region, "s3_region"},
            {keys.prefix, "s3_prefix"},
            {keys.access_key_id, "s3_access_key_id"},
            {keys.storage_class, "s3_storage_class"}
          ] do
        {key, String.trim(params[param] || ""), category: "backups"}
      end

    # Blank means "leave it alone", since the form never renders the stored secret back.
    case String.trim(params["s3_secret_access_key"] || "") do
      "" -> values
      secret -> values ++ [{keys.secret_access_key, secret, category: "backups", encrypt: true}]
    end
  end

  defp target_error_message({:missing_settings, missing}) do
    "Still missing: #{Enum.join(missing, ", ")}."
  end

  defp target_error_message({:relative_backup_root, root}) do
    "#{root} is not an absolute host path."
  end

  defp target_error_message({reason, _where} = error)
       when reason in [:backup_root_not_mounted, :backup_disk_missing, :endpoint_not_an_address] do
    %{summary: summary, fix: fix} = Failure.describe(error)
    String.trim("#{summary} #{fix}")
  end

  defp target_error_message({:target_unavailable, reason}),
    do: "The destination could not be written to: #{inspect(reason)}"

  defp target_error_message(:no_target_configured), do: "No destination is configured."
  defp target_error_message(other), do: "Destination is not usable: #{inspect(other)}"

  # Read-only: opening Settings must not mint a key as a side effect, and must not take
  # the page down when the secrets directory is unwritable. The key itself is put away.
  defp assign_recovery_key(socket) do
    {fingerprint, problem} =
      case BackupKeys.current() do
        {:ok, key} -> {BackupKeys.fingerprint_of(key), nil}
        {:error, :absent} -> {nil, nil}
        {:error, reason} -> {nil, Failure.describe(reason).summary}
      end

    socket
    |> assign(:recovery_key_fingerprint, fingerprint)
    |> assign(:recovery_key_problem, problem)
    |> assign(:recovery_key_confirmation, recovery_key_confirmation())
    |> assign(:revealed_recovery_key, nil)
  end

  defp recovery_key_confirmation do
    case BackupKeys.confirmed() do
      {:ok, _key} -> :confirmed
      {:error, :recovery_key_confirm_again} -> :again
      {:error, _reason} -> :none
    end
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
      <.page_header id="settings-header" title="Settings">
        <:fact class="hl-mono">{@header_base_domain}</:fact>
        <:fact :if={@hiab_version}>HIAB v{@hiab_version}</:fact>
      </.page_header>

      <div class="hl-split">
        <nav id="settings-nav" class="hl-subnav" aria-label="Settings">
          <%= for {group, items} <- @nav do %>
            <div class="hl-caps">{group}</div>
            <a
              :for={{id, label} <- items}
              id={"settings-nav-#{id}"}
              href="#"
              phx-click="switch_section"
              phx-value-section={id}
              aria-current={@active_section == id && "page"}
            >
              {label}
            </a>
          <% end %>
        </nav>

        <%!-- Keyed by `settings_rev`: a new id replaces every input with the server's
             render, which is how Discard and a save clear typed secrets. --%>
        <div id={"settings-section-#{@settings_rev}"} class="min-w-0">
          {section_content(assigns)}
        </div>
      </div>

      <:footer>
        <.savebar id="settings-savebar" changes={@settings_changes}>
          <:consequence>
            <.pill :if={restarts_hiab?(assigns)} id="settings-restarts-hiab" tone="warning">
              Restarts HIAB
            </.pill>
          </:consequence>
          <:actions>
            <button id="settings-discard" type="button" phx-click="discard_settings" class="hl-btn">
              Discard
            </button>
            <.button
              id="settings-save"
              type="submit"
              form="settings-form"
              label="Save changes"
              class="hl-btn hl-btn-primary"
            />
          </:actions>
        </.savebar>
      </:footer>
    </Layouts.app>
    """
  end

  defp section_content(%{active_section: "authentication"} = assigns) do
    ~H"""
    <AuthenticationSection.section
      current_user={@current_user}
      own_address?={@own_address?}
      provider={@provider}
      provider_check={@provider_check}
      provider_certificate={@provider_certificate}
      provider_install={@provider_install}
      provider_progress={@provider_progress}
      provider_failure={@provider_failure}
      provider_link={@provider_link}
      provider_unlink={@provider_unlink}
      oidc_issuer={shown(@settings_params, "oidc", "issuer", @oidc_issuer)}
      oidc_client_id={shown(@settings_params, "oidc", "client_id", @oidc_client_id)}
      oidc_client_secret_placeholder={@oidc_client_secret_placeholder}
      oidc_redirect_uri={@oidc_redirect_uri}
      oidc_check={@oidc_check}
      forward_auth_address={
        shown(@settings_params, "forward_auth", "forward_auth_address", @forward_auth_address)
      }
    />
    """
  end

  # The cluster panel reads `swarm_state`/`swarm_values` in swarm mode and `daemon_facts`
  # otherwise, and `load_section_data/2` assigns only the pair it will read.
  defp section_content(%{active_section: "infrastructure", swarm_mode?: true} = assigns) do
    ~H"""
    <InfrastructureSection.section
      docker_socket_path={@docker_socket_path}
      docker_version_info={@docker_version_info}
      orchestrators={@orchestrators}
      selected_orchestrator={@selected_orchestrator}
      orchestrator_error={@orchestrator_error}
      gateways={@gateways}
      selected_gateway={@selected_gateway}
      adoption_root={shown(@settings_params, "storage", "adoption_root", @adoption_root)}
      managed_root={shown(@settings_params, "storage", "managed_root", @managed_root)}
      swarm_mode?={@swarm_mode?}
      swarm_fields={@swarm_fields}
      swarm_errors={@swarm_errors}
      swarm_state={@swarm_state}
      swarm_values={Map.merge(@swarm_values, Map.get(@settings_params, "swarm", %{}))}
      route_move={@route_move}
      network_range={shown(@settings_params, "network_addresses", "range", @network_range)}
      network_range_refusal={@network_range_refusal}
      sweep_mode={@sweep_mode}
      orphans={@orphans}
    />
    """
  end

  defp section_content(%{active_section: "infrastructure"} = assigns) do
    ~H"""
    <InfrastructureSection.section
      docker_socket_path={@docker_socket_path}
      docker_version_info={@docker_version_info}
      orchestrators={@orchestrators}
      selected_orchestrator={@selected_orchestrator}
      orchestrator_error={@orchestrator_error}
      gateways={@gateways}
      selected_gateway={@selected_gateway}
      adoption_root={shown(@settings_params, "storage", "adoption_root", @adoption_root)}
      managed_root={shown(@settings_params, "storage", "managed_root", @managed_root)}
      swarm_mode?={@swarm_mode?}
      swarm_fields={@swarm_fields}
      swarm_errors={@swarm_errors}
      daemon_facts={@daemon_facts}
      route_move={@route_move}
      network_range={shown(@settings_params, "network_addresses", "range", @network_range)}
      network_range_refusal={@network_range_refusal}
      network_range_untrusted={@network_range_untrusted}
      sweep_mode={@sweep_mode}
      orphans={@orphans}
    />
    """
  end

  defp section_content(%{active_section: "backups"} = assigns) do
    assigns = assign(assigns, :groups, settings_groups(assigns))

    ~H"""
    <BackupsSection.section
      backup_target_status={@backup_target_status}
      backup_target_form={
        to_form(
          Map.merge(
            @backup_target_form.params,
            Map.delete(Map.get(@settings_params, "target", %{}), "s3_secret_access_key")
          ),
          as: :target
        )
      }
      backup_target_kind={
        shown(@settings_params, "target", "kind", @backup_target_form.params["kind"])
      }
      recovery_key_fingerprint={@recovery_key_fingerprint}
      recovery_key_problem={@recovery_key_problem}
      recovery_key_confirmation={@recovery_key_confirmation}
      revealed_recovery_key={@revealed_recovery_key}
      keep_daily={shown(@settings_params, "retention", "keep_daily", to_string(@backup_keep.daily))}
      keep_weekly={
        shown(@settings_params, "retention", "keep_weekly", to_string(@backup_keep.weekly))
      }
      homelab_data={@homelab_data}
      instance_backup_enabled?={checkbox_shown(@settings_params, @groups, "enabled") == "true"}
      instance_backup_time={
        shown(@settings_params, "instance_backup", "time_of_day", @homelab_data.time_of_day)
      }
    />
    """
  end

  defp section_content(%{active_section: "dns"} = assigns) do
    assigns = assign(assigns, :groups, settings_groups(assigns))

    ~H"""
    <DnsSection.section
      registrar_options={@registrar_options}
      dns_provider_options={@dns_provider_options}
      selected_registrar={shown(@settings_params, "dns", "registrar", @selected_registrar)}
      selected_public_dns={
        shown(@settings_params, "dns", "public_dns_provider", @selected_public_dns)
      }
      selected_internal_dns={
        shown(@settings_params, "dns", "internal_dns_provider", @selected_internal_dns)
      }
      cloudflare_token_set?={@cloudflare_token_set?}
      acme_token_set?={@acme_token_set?}
      acme_token_source={@acme_token_source}
      acme_email={
        shown(@settings_params, "dns", Homelab.Infrastructure.acme_email_setting(), @acme_email)
      }
      acme_email_saved?={@acme_email != ""}
      acme_email_error={@acme_email_error}
      namecheap_api_user={shown(@settings_params, "dns", "namecheap_api_user", @namecheap_api_user)}
      namecheap_api_key_set?={@namecheap_api_key_set?}
      namecheap_client_ip={
        shown(@settings_params, "dns", "namecheap_client_ip", @namecheap_client_ip)
      }
      namecheap_use_sandbox={checkbox_shown(@settings_params, @groups, "namecheap_use_sandbox")}
      unifi_host={shown(@settings_params, "dns", "unifi_host", @unifi_host)}
      unifi_api_key_set?={@unifi_api_key_set?}
      unifi_site={shown(@settings_params, "dns", "unifi_site", @unifi_site)}
      unifi_api_version={shown(@settings_params, "dns", "unifi_api_version", @unifi_api_version)}
      unifi_skip_tls_verify={checkbox_shown(@settings_params, @groups, "unifi_skip_tls_verify")}
      host_addresses={@host_addresses}
      dns_publish_address={
        shown(
          @settings_params,
          "dns",
          Homelab.Networking.publish_address_setting(),
          @dns_publish_address
        )
      }
      detected_publish_address={@detected_publish_address}
      pihole_url={shown(@settings_params, "dns", "pihole_url", @pihole_url)}
      pihole_api_key_set?={@pihole_api_key_set?}
    />
    """
  end

  defp section_content(%{active_section: "registry"} = assigns) do
    assigns = assign(assigns, :groups, settings_groups(assigns))

    ~H"""
    <RegistrySection.section
      registry_enabled?={@registry_enabled?}
      registry_state={@registry_state}
      registry_username={shown(@settings_params, "registry", "username", @registry_username)}
      registry_password_set?={@registry_password_set?}
      registry_mirror_enabled?={checkbox_shown(@settings_params, @groups, "mirror_enabled") == "true"}
      registry_host_ip={shown(@settings_params, "registry", "host_ip", @registry_host_ip)}
      registry_host={@registry_host}
      registry_mirror_host={@registry_mirror_host}
    />
    """
  end

  defp section_content(%{active_section: "registries"} = assigns) do
    ~H"""
    <RegistriesSection.section
      ghcr_username={shown(@settings_params, "registry", "ghcr_username", @ghcr_username)}
      ghcr_token_set?={@ghcr_token_set?}
      ecr_configured?={@ecr_configured?}
      docker_hub_token_set?={@docker_hub_token_set?}
    />
    """
  end

  defp section_content(%{active_section: "catalog"} = assigns) do
    ~H"""
    <CatalogSection.section all_catalogs={@all_catalogs} enabled_catalogs={@enabled_catalogs} />
    """
  end

  defp section_content(%{active_section: "import"} = assigns) do
    ~H"""
    <ImportSection.section
      stranded={@stranded}
      stranded_error={@stranded_error}
      incomplete_imports={@incomplete_imports}
      adoption_root={@adoption_root}
      managed_root={@managed_root}
      adoption_total={@adoption_total}
      import_services={@import_services}
      import_existing={@import_existing}
      import_selected={@import_selected}
      import_strategy={@import_strategy}
      import_plan={@import_plan}
      import_error={@import_error}
      import_result={@import_result}
      import_tenant_id={@import_tenant_id}
      tenants={@tenants}
    />
    """
  end

  defp section_content(%{active_section: "observability"} = assigns) do
    ~H"""
    <ObservabilitySection.section
      state={@observability}
      collected={@observability_collected}
      enabled={observability_enabled(assigns) == "true"}
      restarting?={@restarting?}
      confirm_unlink?={@confirm_unlink?}
      link={@stack_link}
    />
    """
  end

  defp section_content(%{active_section: "mail"} = assigns) do
    ~H"""
    <MailSection.section
      state={@mail}
      checked={@mail_checked}
      accounts={@mail_accounts}
      catch_all={shown(@settings_params, "mail", "catch_all", MailSection.catch_all(@mail_accounts))}
      now={@mail_now}
      revealed={@mail_revealed}
      publishing?={@mail_publishing?}
      removing={@mail_removing}
    />
    """
  end

  defp section_content(%{active_section: "users"} = assigns) do
    ~H"""
    <UsersSection.section users={@users} />
    """
  end

  # "general", and any section `switch_section` was handed that is not in `@sections`:
  # it is assigned before `handle_params/3` replaces it with "general".
  defp section_content(assigns) do
    ~H"""
    <GeneralSection.section
      general_form={@general_form}
      instance_name={shown(@settings_params, "general", "instance_name", @instance_name)}
      base_domain={shown(@settings_params, "general", "base_domain", @base_domain)}
      base_domain_error={@base_domain_error}
      wildcard_domains={shown(@settings_params, "general", "wildcard_domains", @wildcard_domains)}
      tls_enforced?={@tls_enforced?}
    />
    """
  end

  defp shown(params, ns, key, saved), do: PendingChanges.shown(params, ns, key, saved)

  defp checkbox_shown(params, groups, key) do
    group = Enum.find(groups, fn group -> Enum.any?(group.fields, &(&1.key == key)) end)
    PendingChanges.shown_checkbox(params, group, key)
  end

  # The URI the AuthController will actually send -- it builds the same path off the
  # endpoint's :url config. A hand-written guess would be worse than nothing: OIDC compares
  # redirect URIs byte-for-byte, and PHX_PORT/PHX_SCHEME can put a port in here that an
  # operator would never think to register.
  defp oidc_redirect_uri do
    HomelabWeb.Endpoint.url() <> "/auth/oidc/callback"
  end

  # How many containers the scan looked at, so "found nothing" can distinguish "you have
  # no containers" from "none of your 14 containers matched the root".
  defp container_total do
    case DockerClient.get("/containers/json?all=true") do
      {:ok, list} when is_list(list) -> length(list)
      _ -> nil
    end
  end

  # `verify_issuer/1` passes an empty issuer because saving one turns enforcement off. A
  # test of one has nothing to discover, so it is not a success.
  defp oidc_check(""), do: %{ok?: false, message: "Enter an issuer URL to test."}

  defp oidc_check(issuer) do
    case verify_issuer(issuer) do
      {:ok, _named} ->
        %{ok?: true, message: "Discovery succeeded — the provider is reachable."}

      {:error, check} ->
        check
    end
  end

  # Returns the issuer the provider's document names, or the failed check to show.
  #
  # Clearing the issuer turns enforcement OFF, which is a legitimate thing to do -- it is
  # how you get back to no-auth -- so an empty issuer passes. Nothing names one then.
  defp verify_issuer(""), do: {:ok, nil}

  # Sign-in is the authorization code flow, so an issuer whose document rules it out
  # fails here as if discovery had.
  defp verify_issuer(issuer) do
    with {:ok, named} <- OidcDiscovery.verify_code_flow(issuer),
         :ok <- as_known(issuer, named) do
      {:ok, named}
    else
      {:error, message} -> {:error, %{ok?: false, message: message}}
      {:another_issuer, check} -> {:error, check}
    end
  end

  # At the address people sign in at now. One that is only typed is not known yet.
  defp as_known(issuer, named) do
    saved = Settings.get("oidc_issuer", "")
    known = if OidcDiscovery.same_issuer?(issuer, saved), do: KnownIssuer.named(saved)

    if is_nil(known) or OidcDiscovery.same_issuer?(named, known) do
      :ok
    else
      message =
        "The provider names the issuer #{named} now, and HIAB knows it as #{known}, so " <>
          "nobody can sign in. Use the new one only if you know why it changed: whoever " <>
          "answers there decides who gets in."

      {:another_issuer, %{ok?: false, message: message, accept: named}}
    end
  end

  # Which of the discovered containers already have an adopted deployment, and where.
  #
  # The lookup lives here rather than in `AdoptionPlanner`: the planner is pure by
  # construction (no DB, no daemon) and this is a DB read. The Import preview is the only
  # place that needs it, and it needs it precisely because discovery CANNOT know — a
  # failed run leaves the original container untouched and unlabelled.
  defp assign_existing_adoptions(socket, services) do
    names = Enum.map(services, & &1.name)
    assign(socket, :import_existing, Adoption.existing_adoptions(names))
  end

  defp refresh_existing_adoptions(socket) do
    assign_existing_adoptions(socket, socket.assigns[:import_services] || [])
  end

  defp default_selection(services) do
    existing = Adoption.existing_adoptions(Enum.map(services, & &1.name))

    services
    |> Enum.reject(&Map.has_key?(existing, &1.name))
    |> MapSet.new(& &1.name)
  end

  defp current_user_label(socket) do
    case socket.assigns[:current_user] do
      %{email: email} when is_binary(email) -> email
      _ -> nil
    end
  end

  defp already_over(%{status: :rolling_back} = release),
    do: "Release ##{release.id} is already being undone."

  defp already_over(release),
    do: "Release ##{release.id} had already finished; nothing to abandon."

  # A move, which is undone rather than left where it stopped.
  defp abandoned_flash(%{status: :rolling_back} = abandoned) do
    "Release ##{abandoned.id} abandoned. The app's previous container is put back, and the " <>
      "release is finished once it is."
  end

  # `abandon_release/2` leaves a live lease with the runner that holds it, so a release
  # still holding one after the abandon has a runner that is still working.
  defp abandoned_flash(%{lease_owner: holder} = abandoned) when is_binary(holder) do
    "Release ##{abandoned.id} abandoned. Its runner, #{holder}, finishes the step or " <>
      "compensation it is running, then nothing else runs; a retry waits for it. " <>
      "Check the service before retrying the import."
  end

  defp abandoned_flash(abandoned) do
    "Release ##{abandoned.id} abandoned. Nothing on the host was touched — " <>
      "check the service before retrying the import."
  end

  # `nil` for an unconfigured root, never a guessed path. The forms render nil as an empty
  # box next to the explanation, which is the honest state — a pre-filled
  # `/root/homelab-managed` reads as a decision somebody made.
  defp resolved_root({:ok, root}), do: root
  defp resolved_root({:error, _reason}), do: nil

  defp selected_import_services(socket) do
    (socket.assigns.import_services || [])
    |> Enum.filter(&MapSet.member?(socket.assigns.import_selected, &1.name))
  end

  defp build_import_plan(socket) do
    Homelab.Deployments.AdoptionPlanner.build_plan(selected_import_services(socket),
      strategy: socket.assigns.import_strategy
    )
  end

  defp enabled_catalog_ids do
    case Settings.get("enabled_catalogs") do
      nil ->
        ["os_bases"]

      json when is_binary(json) ->
        case Jason.decode(json) do
          {:ok, ids} when is_list(ids) -> ids
          _ -> ["os_bases"]
        end
    end
  end

  defp sweep_mode_label("sever_only"), do: "sever only"
  defp sweep_mode_label("armed"), do: "armed"
  defp sweep_mode_label("paused"), do: "paused"
  defp sweep_mode_label(other), do: other

  # --- Import errors ---------------------------------------------------------
  #
  # `inspect(reason)` put a raw tuple and a 64-character container id on screen, which is
  # what "Import failed for sabnzbd: {:netns_child_not_adoptable, "68aa952b..."}" was. The
  # id is the only actionable part of that message and it was the least readable.

  defp import_error({:netns_donor_not_selected, container_id}) do
    "it routes all of its traffic through container #{short_id(container_id)}, which is not " <>
      "in this import. Select that container too — a VPN client and the apps behind it have " <>
      "to be adopted together, or the apps would come up outside the tunnel."
  end

  defp import_error(:already_adopted),
    do: "it is already adopted. Remove the existing deployment first if you want to redo it."

  defp import_error(:release_in_flight),
    do:
      "a release is already running for it. Wait for that to finish, then retry — " <>
        "or, if it is stuck, abandon it from the list above."

  defp import_error({:adopted_elsewhere, detail}) do
    "it is already imported into #{detail.space || "another space"} as deployment " <>
      "##{detail.deployment_id}. One container can only belong to one deployment — two " <>
      "would both claim the same container. Retry the import into that space, or remove " <>
      "that deployment first."
  end

  defp import_error(%Ecto.Changeset{} = changeset),
    do: Homelab.ChangesetErrors.to_sentence(changeset)

  defp import_error(reason), do: inspect(reason)

  defp reclaim_error({:redeploy_refused, reason}) do
    "its re-deploy would be refused (#{inspect(reason)}). Nothing was removed: its Swarm " <>
      "service is still running it. Reclaim it again once the cause is fixed."
  end

  defp reclaim_error(:nothing_to_reclaim), do: "it has no workload recorded."

  defp short_id(id) when is_binary(id), do: String.slice(id, 0, 12)
  defp short_id(id), do: inspect(id)

  # --- Settings writes -------------------------------------------------------
  #
  # The distinction these three exist for: "the field was not on screen" and "the field
  # was on screen and the operator emptied it" arrive identically as a missing or blank
  # param, and every writer here used to collapse both to "leave it alone". That made
  # the "None" option on all three DNS provider selects unreachable, and made every
  # credential impossible to remove — a token you believe you revoked was still in
  # `system_settings`.

  # Saves a group's `Settings.put_all/1` changes, all or none. `{:error, socket}`, with
  # the refused setting and why in the flash, when one is refused.
  defp put_group(changes, socket) do
    case Settings.put_all(changes) do
      :ok ->
        :ok

      {:error, changeset} ->
        {:error,
         put_flash(socket, :error, "Nothing was saved. " <> Settings.describe_refusal(changeset))}
    end
  end

  # Absent from params → the field was not rendered; leave the stored value alone.
  # Present and blank → the operator cleared it; delete it. `key` is the setting the
  # param `param` is stored under.
  defp setting_change(params, param, key \\ nil) do
    key = key || param

    case Map.get(params, param, :absent) do
      :absent ->
        []

      value when is_binary(value) ->
        if String.trim(value) == "",
          do: [{:delete, key}],
          else: [{key, String.trim(value)}]

      _ ->
        []
    end
  end

  # A secret field renders a placeholder, never its value, so blank means "unchanged" and
  # there is no way to express "clear" through it. `clear_setting` is that affordance.
  # Which credential the proxy would actually use, not which ones are stored — the
  # question an operator has here is "is TLS going to work, and from what".
  defp acme_token_source do
    case Homelab.Infrastructure.dns_token_source() do
      {source, _token} -> source
      nil -> nil
    end
  end

  defp secret_change(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> [{key, value, encrypt: true}]
      _ -> []
    end
  end

  # Every box on screen posts "true" or "false": it follows a hidden input of the same name
  # carrying "false". A box that posts nothing was not on screen — inside an `:if`-hidden
  # section — and is left alone, or an unrelated save silently flips it (this is what
  # pointed a sandboxed Namecheap registrar at production).
  defp checkbox_change(params, key) do
    case Map.fetch(params, key) do
      {:ok, value} when value in ["true", "false"] -> [{key, value}]
      :error -> []
    end
  end
end
