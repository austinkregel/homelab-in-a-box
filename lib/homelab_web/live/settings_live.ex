defmodule HomelabWeb.SettingsLive do
  use HomelabWeb, :live_view

  alias Homelab.Tenants
  alias Homelab.Settings
  alias Homelab.Accounts
  alias Homelab.Docker.Client, as: DockerClient
  alias Homelab.Infrastructure.DaemonFacts
  alias Homelab.Deployments.AdoptionPolicy
  alias Homelab.Deployments.PermanentHome
  alias Homelab.Infrastructure.SwarmSettings
  alias Homelab.Backups.Keys, as: BackupKeys
  alias Homelab.Backups.TargetConfig

  alias HomelabWeb.SettingsLive.{
    AuthenticationSection,
    BackupsSection,
    CatalogSection,
    DangerZoneSection,
    DnsSection,
    GeneralSection,
    ImportSection,
    InfrastructureSection,
    RegistriesSection,
    RegistrySection,
    UsersSection
  }

  @sections [
    {"general", "General", "hero-cog-6-tooth"},
    {"authentication", "Authentication", "hero-key"},
    {"infrastructure", "Infrastructure", "hero-server-stack"},
    {"backups", "Backups", "hero-shield-check"},
    {"dns", "DNS & Domains", "hero-globe-alt"},
    {"registry", "Registry", "hero-cube"},
    {"registries", "Registries", "hero-archive-box"},
    {"catalog", "Catalog", "hero-rectangle-stack"},
    {"import", "Import", "hero-arrow-down-tray"},
    {"users", "Users", "hero-user-group"},
    {"danger_zone", "Danger Zone", "hero-exclamation-triangle"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    tenants = Tenants.list_active_tenants()

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:tenants, tenants)
      |> assign(:sections, @sections)
      |> assign(:active_section, "general")
      |> load_section_data("general")

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    section = params["section"] || "general"
    section = if section in Enum.map(@sections, &elem(&1, 0)), do: section, else: "general"

    {:noreply,
     socket
     |> assign(:active_section, section)
     |> load_section_data(section)}
  end

  @impl true
  def handle_event("switch_section", %{"section" => section}, socket) do
    {:noreply,
     socket
     |> assign(:active_section, section)
     |> push_patch(to: ~p"/settings?section=#{section}")
     |> load_section_data(section)}
  end

  def handle_event("select_backup_target_kind", %{"kind" => kind}, socket) do
    {:noreply, assign(socket, :backup_target_kind, kind)}
  end

  def handle_event("save_backup_target", %{"target" => params}, socket) do
    keys = TargetConfig.settings_keys()
    kind = params["kind"]

    Settings.set(keys.kind, kind, category: "backups")
    Settings.set(keys.compression, params["compression"] || "gzip", category: "backups")

    case kind do
      "local_disk" ->
        Settings.set(keys.root, String.trim(params["root"] || ""), category: "backups")

      "s3" ->
        save_s3_settings(keys.s3, params)
    end

    socket = assign_backup_target(socket)

    case socket.assigns.backup_target_status do
      {:ok, module, _config} ->
        {:noreply,
         put_flash(socket, :info, "Backups will be written to #{module.display_name()}.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, target_error_message(reason))}
    end
  end

  def handle_event("generate_recovery_key", _params, socket) do
    # Revealed straight away: a key the operator never saw is a key they cannot escrow,
    # and escrow is the only thing standing between a dead machine and unreadable backups.
    key = BackupKeys.ensure!()

    {:noreply,
     socket
     |> assign(:recovery_key_fingerprint, BackupKeys.fingerprint_of(key))
     |> assign(:recovery_key_escrowed?, BackupKeys.escrowed?())
     |> assign(:revealed_recovery_key, BackupKeys.format(key))}
  end

  def handle_event("reveal_recovery_key", _params, socket) do
    case BackupKeys.read() do
      {:ok, key} ->
        {:noreply, assign(socket, :revealed_recovery_key, BackupKeys.format(key))}

      {:error, :absent} ->
        {:noreply,
         socket
         |> assign(:recovery_key_fingerprint, nil)
         |> put_flash(:error, "No recovery key is stored on this instance.")}
    end
  end

  def handle_event("hide_recovery_key", _params, socket) do
    {:noreply, assign(socket, :revealed_recovery_key, nil)}
  end

  def handle_event("confirm_recovery_key_escrow", _params, socket) do
    :ok = BackupKeys.mark_escrowed()

    {:noreply,
     socket
     |> assign(:recovery_key_escrowed?, true)
     |> assign(:revealed_recovery_key, nil)
     |> put_flash(:info, "Recovery key marked as stored.")}
  end

  def handle_event(
        "save_general",
        %{"general" => %{"instance_name" => name, "base_domain" => domain} = general},
        socket
      ) do
    Settings.set("instance_name", name)
    Settings.set("base_domain", domain)
    Settings.set("wildcard_domains", Map.get(general, "wildcard_domains", ""))

    {:noreply,
     socket
     |> assign(:instance_name, name)
     |> assign(:base_domain, domain)
     |> put_flash(:info, "General settings saved!")}
  end

  def handle_event("save_registry", params, socket) do
    registry_params = params["registry"] || %{}
    registry_name = registry_params["registry"] || registry_params["registry_name"]

    case registry_name do
      "ghcr" ->
        token = registry_params["ghcr_token"] || ""
        if token != "", do: Settings.set("ghcr_token", token, encrypt: true)

        username = registry_params["ghcr_username"] || ""
        if username != "", do: Settings.set("ghcr_username", username)

      "ecr" ->
        key = registry_params["ecr_access_key"] || ""
        secret = registry_params["ecr_secret_key"] || ""
        region = registry_params["ecr_region"] || ""
        if key != "", do: Settings.set("ecr_access_key", key, encrypt: true)
        if secret != "", do: Settings.set("ecr_secret_key", secret, encrypt: true)
        if region != "", do: Settings.set("ecr_region", region)

      "docker_hub" ->
        token = registry_params["docker_hub_token"] || ""
        if token != "", do: Settings.set("docker_hub_token", token, encrypt: true)

      _ ->
        :ok
    end

    {:noreply,
     socket
     |> load_section_data("registries")
     |> put_flash(:info, "Registry settings saved!")}
  end

  def handle_event("save_self_hosted_registry", %{"registry" => params}, socket) do
    if (params["username"] || "") != "", do: Settings.set("registry_username", params["username"])

    if (params["password"] || "") != "",
      do: Settings.set("registry_password", params["password"], encrypt: true)

    if (params["host_ip"] || "") != "", do: Settings.set("registry_host_ip", params["host_ip"])
    Settings.set("registry_mirror_enabled", params["mirror_enabled"] || "false")

    {:noreply,
     socket
     |> load_section_data("registry")
     |> put_flash(:info, "Registry settings saved.")}
  end

  # Saving an issuer + client id turns OIDC enforcement on for every route. If the issuer
  # is unreachable or wrong, the operator is locked out of the very page that would fix
  # it (fail-open only reaches break-glass when break-glass is armed; otherwise it is a
  # 503). So discovery is VERIFIED before the settings are written -- a configuration that
  # cannot work is refused rather than persisted.
  def handle_event("save_oidc", %{"oidc" => params}, socket) do
    issuer = String.trim(params["issuer"] || "")
    client_id = String.trim(params["client_id"] || "")
    secret = params["client_secret"] || ""

    case verify_issuer(issuer) do
      {:error, message} ->
        {:noreply,
         socket
         |> assign(:oidc_check, %{ok?: false, message: message})
         |> put_flash(:error, "Not saved — the provider could not be verified.")}

      :ok ->
        Settings.set("oidc_issuer", issuer, category: "auth")
        Settings.set("oidc_client_id", client_id, category: "auth")

        # Blank means "keep the existing one" -- the form never renders the stored secret
        # back, so an empty field is the normal state of an edit that isn't rotating it.
        if secret != "",
          do: Settings.set("oidc_client_secret", secret, category: "auth", encrypt: true)

        {:noreply,
         socket
         |> load_section_data("authentication")
         |> assign(:oidc_check, %{ok?: true, message: "Discovery succeeded. OIDC is configured."})
         |> put_flash(:info, "OIDC settings saved.")}
    end
  end

  # Deliberately NOT part of `save_oidc`: that handler refuses to persist anything when
  # discovery fails, and the forward-auth endpoint is a different component from the
  # issuer. Bundling them would make an unreachable OIDC provider block a change to the
  # proxy address — including the change that fixes it.
  def handle_event("save_forward_auth", %{"forward_auth" => params}, socket) do
    put_setting(params, "forward_auth_address")

    {:noreply,
     socket
     |> load_section_data("authentication")
     |> put_flash(:info, "Forward-auth endpoint saved.")}
  end

  def handle_event("test_oidc", _params, socket) do
    check =
      case verify_issuer(socket.assigns.oidc_issuer) do
        :ok -> %{ok?: true, message: "Discovery succeeded — the provider is reachable."}
        {:error, message} -> %{ok?: false, message: message}
      end

    {:noreply, assign(socket, :oidc_check, check)}
  end

  def handle_event("enable_registry", _params, socket) do
    Settings.set("registry_enabled", "true")

    socket =
      case Homelab.Infrastructure.Registry.ensure_registry() do
        {:ok, _} ->
          if Settings.get("registry_mirror_enabled") == "true" do
            _ = Homelab.Infrastructure.Registry.ensure_registry_proxy()
          end

          put_flash(socket, :info, "Registry provisioned. It may take a moment for TLS to issue.")

        {:error, :missing_credentials} ->
          Settings.set("registry_enabled", "false")
          put_flash(socket, :error, "Set a username and password before enabling the registry.")

        {:error, reason} ->
          Settings.set("registry_enabled", "false")
          put_flash(socket, :error, "Failed to provision registry: #{inspect(reason)}")
      end

    {:noreply, load_section_data(socket, "registry")}
  end

  def handle_event("disable_registry", _params, socket) do
    Settings.set("registry_enabled", "false")
    _ = Homelab.Infrastructure.Registry.teardown()

    {:noreply,
     socket
     |> load_section_data("registry")
     |> put_flash(:info, "Registry stopped. Data volumes were kept.")}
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

  # The adoption root is the ONE setting that decides whether discovery sees anything, and
  # it had no UI at all -- so a scan that matched nothing looked like "you have nothing to
  # import" rather than "you are looking in the wrong place".
  #
  # It is compared against the HOST paths Docker reports for bind mounts, so it must be a
  # host path. The default is System.user_home() <> "/homelab", which inside this
  # container resolves to /root/homelab -- a path no host bind will ever start with.
  def handle_event("save_adoption_root", %{"adoption" => %{"root" => root}}, socket) do
    root = String.trim(root)

    if String.starts_with?(root, "/") do
      Settings.set("adoption_root", root, category: "adoption")

      {:noreply,
       socket
       |> assign(:adoption_root, resolved_root(AdoptionPolicy.fetch_adoption_root()))
       |> put_flash(:info, "Adoption root set to #{root}. Re-scan to discover.")}
    else
      {:noreply, put_flash(socket, :error, "The adoption root must be an absolute host path.")}
    end
  end

  # The managed root is where adopted BYTES land, so an unset one is worse than an unset
  # adoption root: discovery merely finds nothing, but a migrate-strategy import writes
  # the operator's data to a `System.user_home()` path that the daemon then applies to the
  # HOST — `/root/homelab-managed`, somewhere nobody chose. `PermanentHome` now refuses
  # that outright when containerized; this is the control that resolves the refusal, and
  # it sits next to the adoption root because they are set in the same sitting.
  def handle_event("save_managed_root", %{"managed" => %{"root" => root}}, socket) do
    root = String.trim(root)

    if String.starts_with?(root, "/") do
      Settings.set("managed_root", root, category: "adoption")

      {:noreply,
       socket
       |> assign(:managed_root, resolved_root(PermanentHome.fetch_managed_root()))
       |> put_flash(:info, "Managed root set to #{root}.")}
    else
      {:noreply, put_flash(socket, :error, "The managed root must be an absolute host path.")}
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
  # is deliberately not offered anywhere in this UI.
  def handle_event("abandon_release", %{"id" => id}, socket) do
    case Homelab.Deployments.Releases.get_release(String.to_integer(id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "That release no longer exists.")}

      release ->
        case Homelab.Deployments.Releases.abandon_release(release, by: current_user_label(socket)) do
          {:ok, _abandoned} ->
            {:noreply,
             socket
             |> refresh_existing_adoptions()
             |> load_section_data("import")
             |> put_flash(
               :info,
               "Release ##{release.id} abandoned. Nothing on the host was touched — " <>
                 "check the service before retrying the import."
             )}

          {:noop, _} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "Release ##{release.id} had already finished; nothing to abandon."
             )}
        end
    end
  end

  def handle_event("reclaim_deployment", %{"id" => id}, socket) do
    deployment = Homelab.Deployments.get_deployment!(String.to_integer(id))

    case Homelab.Deployments.Reclaim.reclaim(deployment) do
      {:ok, reclaimed} ->
        {:noreply,
         socket
         |> load_section_data("import")
         |> put_flash(
           :info,
           "Reclaimed #{reclaimed.app_template.name} — recreated as container " <>
             "#{String.slice(reclaimed.external_id || "", 0, 12)}."
         )}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not reclaim it — #{reclaim_error(reason)}")}
    end
  end

  def handle_event("save_orchestrator", %{"driver" => driver_id}, socket) do
    Settings.set("orchestrator", driver_id)

    {:noreply,
     socket
     |> assign(:selected_orchestrator, driver_id)
     |> put_flash(:info, "Orchestrator updated!")}
  end

  def handle_event("save_gateway", %{"driver" => driver_id}, socket) do
    Settings.set("gateway", driver_id)

    {:noreply,
     socket
     |> assign(:selected_gateway, driver_id)
     |> put_flash(:info, "Gateway updated!")}
  end

  def handle_event("save_swarm_settings", %{"swarm" => params}, socket) do
    case SwarmSettings.update(params) do
      {:ok, state} ->
        {:noreply,
         socket
         |> assign(:swarm_state, {:ok, state})
         |> assign(:swarm_values, state.values)
         |> assign(:swarm_errors, %{})
         |> put_flash(:info, "Swarm cluster settings saved.")}

      # Field errors come back as a map keyed by field. Keep what the user typed on
      # screen next to the error — re-rendering the saved values would silently
      # discard the edit they were told to fix.
      {:error, errors} when is_map(errors) ->
        {:noreply,
         socket
         |> assign(:swarm_values, params)
         |> assign(:swarm_errors, errors)
         |> put_flash(:error, "Nothing was changed — check the highlighted fields.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:swarm_errors, %{})
         |> put_flash(
           :error,
           "Could not update the swarm: #{InfrastructureSection.swarm_error_message(reason)}"
         )}
    end
  end

  def handle_event("save_storage_roots", %{"storage" => params}, socket) do
    # Persist to Settings AND put_env for immediate effect this run (the modules
    # read the ETS-cached setting first, which set/3 populates).
    for {key, value} <- [
          {"adoption_root", params["adoption_root"]},
          {"managed_root", params["managed_root"]}
        ],
        is_binary(value) and String.trim(value) != "" do
      trimmed = String.trim(value)
      Settings.set(key, trimmed, category: "infrastructure")
      Application.put_env(:homelab, String.to_existing_atom(key), trimmed)
    end

    {:noreply,
     socket
     |> put_flash(:info, "Storage roots updated.")
     |> load_section_data("infrastructure")}
  end

  # Deleting `setup_completed` is not a navigation aid. `RequireAuth` deliberately lets
  # EVERY request through while that key is false -- that fail-open is what makes the
  # wizard reachable before any user exists -- so clearing it switches authentication
  # off for the entire instance until the wizard is finished again. Two guards, both
  # kept at this call site so they hold before A5's route-level `:require_admin` lands
  # and remain true defence-in-depth after it:
  #
  #   * admin only: a member could otherwise turn auth off for everybody.
  #   * refuse without OIDC: re-running setup with a working issuer/client id is
  #     recoverable -- you finish the wizard and enforcement comes back. Without one
  #     there is nothing to finish it with, so the instance would be left open with no
  #     way to close it except a pre-placed break-glass token.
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
           "Refusing to re-run setup: no OIDC Issuer URL and Client ID are configured. Re-running setup turns authentication off for this instance until the wizard is finished, and without a working provider there is nothing to finish it with. Configure Authentication first."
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

    {:noreply, load_section_data(socket, "danger_zone")}
  end

  def handle_event("save_sweep_mode", %{"mode" => mode}, socket)
      when mode in ~w(sever_only armed paused) do
    {:ok, _} = Settings.set("reconciler_sweep_mode", mode, category: "reconciler")

    {:noreply,
     socket
     |> put_flash(:info, "Orphan sweep mode set to #{sweep_mode_label(mode)}.")
     |> load_section_data("danger_zone")}
  end

  def handle_event("save_sweep_mode", _params, socket) do
    {:noreply, put_flash(socket, :error, "Unknown sweep mode.")}
  end

  def handle_event("toggle_catalog", %{"id" => id}, socket) do
    enabled = enabled_catalog_ids()
    updated = if id in enabled, do: List.delete(enabled, id), else: [id | enabled]
    {:ok, _} = Settings.set("enabled_catalogs", Jason.encode!(updated))

    {:noreply,
     socket
     |> put_flash(:info, "Catalog sources updated.")
     |> load_section_data("catalog")}
  end

  def handle_event("remove_orphan", %{"id" => id}, socket) do
    socket =
      case Homelab.Services.Reconciler.remove_orphan(id) do
        :ok ->
          put_flash(socket, :info, "Orphaned container removed.")

        {:error, :not_orphaned} ->
          put_flash(socket, :error, "That container is no longer tracked.")

        {:error, reason} ->
          put_flash(socket, :error, "Could not remove container: #{inspect(reason)}")
      end

    {:noreply, load_section_data(socket, "danger_zone")}
  end

  # Reveals the credential fields for whichever provider is selected, without saving.
  # Reads the SELECTS only — the secret inputs are left alone so a half-typed token is
  # never echoed back or persisted mid-edit.
  def handle_event("dns_selection_changed", %{"dns" => params}, socket) do
    {:noreply,
     socket
     |> assign(:selected_registrar, params["registrar"] || socket.assigns.selected_registrar)
     |> assign(
       :selected_public_dns,
       params["public_dns_provider"] || socket.assigns.selected_public_dns
     )
     |> assign(
       :selected_internal_dns,
       params["internal_dns_provider"] || socket.assigns.selected_internal_dns
     )}
  end

  def handle_event("dns_selection_changed", _params, socket), do: {:noreply, socket}

  def handle_event("save_dns", %{"dns" => params}, socket) do
    # Secrets: the field renders a `••••••••` placeholder and never the value, so a blank
    # submission cannot be told apart from "leave it alone" — it means unchanged. The
    # "Clear" affordance next to each one is how you actually remove a credential.
    put_secret(params, "cloudflare_api_token")
    put_secret(params, "acme_dns_api_token")
    put_secret(params, "unifi_api_key")
    put_secret(params, "pihole_api_key")
    put_secret(params, "namecheap_api_key")

    # Everything else renders its current value back into the form, so a blank IS a
    # deliberate clear. Every one of these used to be `if value != "", do: set` — which
    # made the "None" option on all three provider selects do nothing at all, with a
    # "DNS settings saved!" flash and the old provider back in the box on re-render.
    # There was no other way to stop the platform writing records at Cloudflare.
    put_setting(params, "registrar")
    put_setting(params, "public_dns_provider")
    put_setting(params, "internal_dns_provider")
    put_setting(params, "unifi_host")
    put_setting(params, "unifi_site")
    put_setting(params, "unifi_api_version")
    put_setting(params, "pihole_url")
    put_setting(params, Homelab.Networking.publish_address_setting())
    put_setting(params, "namecheap_api_user")
    put_setting(params, "namecheap_client_ip")

    # Checkboxes post nothing when unchecked — and nothing when their whole section is
    # `:if`-hidden, which is indistinguishable. Only write one when its section was
    # actually on screen, or saving from a different registrar silently flips it.
    put_checkbox(params, "unifi_skip_tls_verify", params["public_dns_provider"] == "unifi")
    put_checkbox(params, "namecheap_use_sandbox", params["registrar"] == "namecheap")

    {:noreply,
     socket
     |> load_section_data("dns")
     |> put_flash(:info, "DNS settings saved!")}
  end

  # The only way to REMOVE a stored credential.
  #
  # Secret fields render a `••••••••` placeholder and never their value, so a blank
  # submission means "unchanged" — which left every token, key and password in
  # `system_settings` permanently, including ones the operator had revoked at the
  # provider and believed were gone from here.
  def handle_event("clear_setting", %{"key" => key}, socket) do
    Settings.delete(key)

    {:noreply,
     socket
     |> load_section_data(socket.assigns.active_section)
     |> put_flash(:info, "Cleared #{key}.")}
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
            {:noreply,
             put_flash(socket, :error, HomelabWeb.ChangesetErrors.to_sentence(changeset))}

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

  defp load_section_data(socket, "general") do
    params = %{
      "instance_name" => Settings.get("instance_name", ""),
      "base_domain" => Settings.get("base_domain", ""),
      "wildcard_domains" => Settings.get("wildcard_domains", "")
    }

    assign(socket, :instance_name, params["instance_name"])
    |> assign(:base_domain, params["base_domain"])
    |> assign(:wildcard_domains, params["wildcard_domains"])
    |> assign(:general_form, to_form(params, as: :general))
  end

  defp load_section_data(socket, "authentication") do
    assign(socket, :oidc_issuer, Settings.get("oidc_issuer", ""))
    |> assign(:oidc_client_id, Settings.get("oidc_client_id", ""))
    |> assign(
      :oidc_client_secret_placeholder,
      if(Settings.get("oidc_client_secret"), do: "••••••••", else: "")
    )
    |> assign(:oidc_redirect_uri, oidc_redirect_uri())
    # The RESOLVED address, not the raw setting: with the key unset this shows the
    # default that is actually in effect, so the field never implies "nothing is
    # configured" when a hardcoded default is doing the work.
    |> assign(:forward_auth_address, Homelab.Config.forward_auth_address())
    |> assign_new(:oidc_check, fn -> nil end)
  end

  defp load_section_data(socket, "infrastructure") do
    socket_path = DockerClient.socket_path()

    version_info =
      case DockerClient.get("/version") do
        {:ok, body} -> {:ok, body}
        {:error, reason} -> {:error, reason}
      end

    current_orchestrator = Homelab.Config.orchestrator()

    current_id =
      if current_orchestrator && function_exported?(current_orchestrator, :driver_id, 0),
        do: current_orchestrator.driver_id(),
        else: nil

    current_gateway = Homelab.Config.gateway()

    current_gateway_id =
      if current_gateway && function_exported?(current_gateway, :driver_id, 0),
        do: current_gateway.driver_id(),
        else: nil

    # The cluster panel follows the *selected* orchestrator, not the daemon: if the
    # operator has chosen Swarm we owe them the Swarm levers even when the daemon
    # says it is not in a swarm — that mismatch is itself the thing to show them.
    swarm_mode? = current_id == Homelab.Orchestrators.DockerSwarm.driver_id()

    socket =
      assign(socket, :docker_socket_path, socket_path)
      |> assign(:docker_version_info, version_info)
      |> assign(:orchestrators, Homelab.Config.orchestrators())
      |> assign(:selected_orchestrator, current_id)
      |> assign(:gateways, Homelab.Config.gateways())
      |> assign(:selected_gateway, current_gateway_id)
      |> assign(:adoption_root, resolved_root(AdoptionPolicy.fetch_adoption_root()))
      |> assign(:managed_root, resolved_root(PermanentHome.fetch_managed_root()))
      |> assign(:swarm_mode?, swarm_mode?)
      |> assign(:swarm_fields, SwarmSettings.fields())
      |> assign(:swarm_errors, %{})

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
      assign(socket, :daemon_facts, DaemonFacts.load())
    end
  end

  defp load_section_data(socket, "dns") do
    socket
    |> assign(:cloudflare_token_set?, Settings.get("cloudflare_api_token") != nil)
    |> assign(:acme_token_set?, Settings.get("acme_dns_api_token") != nil)
    |> assign(:acme_token_source, acme_token_source())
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

  defp load_section_data(socket, "registries") do
    socket
    |> assign(:ghcr_token_set?, Settings.get("ghcr_token") != nil)
    |> assign(:ghcr_username, Settings.get("ghcr_username") || "")
    |> assign(:ecr_configured?, Settings.get("ecr_access_key") != nil)
    |> assign(:docker_hub_token_set?, Settings.get("docker_hub_token") != nil)
  end

  defp load_section_data(socket, "registry") do
    base_domain = Homelab.Config.base_domain()

    assign(socket, :registry_enabled?, Settings.get("registry_enabled") == "true")
    |> assign(:registry_username, Settings.get("registry_username", ""))
    |> assign(:registry_password_set?, Settings.get("registry_password") != nil)
    |> assign(:registry_mirror_enabled?, Settings.get("registry_mirror_enabled") == "true")
    |> assign(:registry_host_ip, Settings.get("registry_host_ip", ""))
    |> assign(:registry_host, "registry.#{base_domain}")
    |> assign(:registry_mirror_host, "proxy-registry.#{base_domain}")
  end

  defp load_section_data(socket, "import") do
    socket
    |> assign(:adoption_root, resolved_root(AdoptionPolicy.fetch_adoption_root()))
    |> assign(:managed_root, resolved_root(PermanentHome.fetch_managed_root()))
    # Deployments left behind by an orchestrator switch. Distinct from discovery: these are
    # already managed, their data is already plane-owned, and there is nothing to migrate
    # but the workload itself. See `Homelab.Deployments.Reclaim`.
    |> assign(:stranded, Homelab.Deployments.Reclaim.stranded())
    # Adopted deployments that never finished — :pending with no external_id. READ-ONLY:
    # they are the residue of failed imports (including the ones the inert space selector
    # left in the wrong space), and the platform cannot tell damage from a deliberate
    # choice, so it shows them and never touches them.
    |> assign(:incomplete_imports, Homelab.Deployments.Adoption.incomplete_imports())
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

  defp load_section_data(socket, "users") do
    assign(socket, :users, Accounts.list_users())
  end

  defp load_section_data(socket, "catalog") do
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
  defp load_section_data(socket, "backups") do
    socket
    |> assign(:recovery_key_fingerprint, recovery_key_fingerprint())
    |> assign(:recovery_key_escrowed?, BackupKeys.escrowed?())
    |> assign(:revealed_recovery_key, nil)
    |> assign_backup_target()
  end

  defp load_section_data(socket, "danger_zone") do
    socket
    |> assign(:sweep_mode, Settings.get("reconciler_sweep_mode", "sever_only"))
    |> assign(:orphans, Homelab.Services.Reconciler.list_orphans())
    |> assign(:tls_enforced?, Homelab.Infrastructure.tls_enforced?())
  end

  defp load_section_data(socket, _), do: socket

  defp assign_backup_target(socket) do
    keys = TargetConfig.settings_keys()

    socket
    |> assign(:backup_target_kind, Settings.get(keys.kind) || "local_disk")
    |> assign(:backup_target_status, TargetConfig.resolve())
    |> assign(
      :backup_target_form,
      to_form(
        %{
          "kind" => Settings.get(keys.kind) || "local_disk",
          "compression" => Settings.get(keys.compression) || "gzip",
          "root" => Settings.get(keys.root) || "",
          "s3_endpoint" => Settings.get(keys.s3.endpoint) || "",
          "s3_bucket" => Settings.get(keys.s3.bucket) || "",
          "s3_region" => Settings.get(keys.s3.region) || "",
          "s3_prefix" => Settings.get(keys.s3.prefix) || "",
          "s3_access_key_id" => Settings.get(keys.s3.access_key_id) || "",
          # Never echoed back — a rendered secret is a secret in the page source.
          "s3_secret_access_key" => "",
          "s3_storage_class" => Settings.get(keys.s3.storage_class) || ""
        },
        as: :target
      )
    )
  end

  defp save_s3_settings(keys, params) do
    for {key, param} <- [
          {keys.endpoint, "s3_endpoint"},
          {keys.bucket, "s3_bucket"},
          {keys.region, "s3_region"},
          {keys.prefix, "s3_prefix"},
          {keys.access_key_id, "s3_access_key_id"},
          {keys.storage_class, "s3_storage_class"}
        ] do
      Settings.set(key, String.trim(params[param] || ""), category: "backups")
    end

    # Blank means "leave it alone", since the form never renders the stored secret back.
    case String.trim(params["s3_secret_access_key"] || "") do
      "" -> :ok
      secret -> Settings.set(keys.secret_access_key, secret, category: "backups", encrypt: true)
    end
  end

  defp target_error_message({:missing_settings, missing}) do
    "Still missing: #{Enum.join(missing, ", ")}."
  end

  defp target_error_message({:relative_backup_root, root}) do
    "#{root} is not an absolute host path."
  end

  defp target_error_message(:no_target_configured), do: "No destination is configured."
  defp target_error_message(other), do: "Destination is not usable: #{inspect(other)}"

  # Read-only: opening Settings must not mint a key as a side effect, and must not take
  # the page down when the secrets directory is unwritable.
  defp recovery_key_fingerprint do
    case BackupKeys.read() do
      {:ok, key} -> BackupKeys.fingerprint_of(key)
      {:error, :absent} -> nil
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
    >
      <div class="space-y-10">
        <%!-- Page header --%>
        <div class="relative overflow-hidden rounded-lg bg-gradient-to-br from-primary/15 via-primary/5 to-transparent border border-primary/10 px-8 py-8">
          <div class="absolute -top-20 -right-20 w-64 h-64 bg-primary/5 rounded-full blur-3xl"></div>
          <div class="relative">
            <div class="flex items-center gap-3 mb-2">
              <div class="w-10 h-10 rounded-lg bg-primary/20 flex items-center justify-center">
                <.icon name="hero-cog-6-tooth-solid" class="size-5 text-primary" />
              </div>
              <h1 class="text-2xl font-bold text-base-content tracking-tight">Settings</h1>
            </div>
            <p class="text-sm text-base-content/50 max-w-lg leading-relaxed mt-1">
              Configure your Homelab instance, authentication, and integrations.
            </p>
          </div>
        </div>

        <div class="flex flex-col lg:flex-row gap-8">
          <%!-- Sidebar tabs --%>
          <aside class="lg:w-56 flex-shrink-0">
            <nav class="rounded-lg border border-base-content/[0.06] bg-base-100 overflow-hidden">
              <button
                :for={{id, label, icon} <- @sections}
                type="button"
                phx-click="switch_section"
                phx-value-section={id}
                class={[
                  "w-full flex items-center gap-3 px-4 py-3 text-left text-sm font-medium transition-colors cursor-pointer border-b border-base-content/[0.04] last:border-b-0",
                  @active_section == id && "bg-primary/10 text-primary",
                  @active_section != id &&
                    "text-base-content/60 hover:bg-base-content/[0.03] hover:text-base-content"
                ]}
              >
                <.icon name={icon} class="size-5" />
                {label}
              </button>
            </nav>
          </aside>

          <%!-- Section content --%>
          <div class="flex-1 min-w-0">
            <div class="rounded-lg border border-base-content/[0.06] bg-base-100 overflow-hidden">
              {section_content(assigns)}
            </div>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp section_content(%{active_section: "authentication"} = assigns) do
    ~H"""
    <AuthenticationSection.section
      oidc_issuer={@oidc_issuer}
      oidc_client_id={@oidc_client_id}
      oidc_client_secret_placeholder={@oidc_client_secret_placeholder}
      oidc_redirect_uri={@oidc_redirect_uri}
      oidc_check={@oidc_check}
      forward_auth_address={@forward_auth_address}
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
      gateways={@gateways}
      selected_gateway={@selected_gateway}
      adoption_root={@adoption_root}
      managed_root={@managed_root}
      swarm_mode?={@swarm_mode?}
      swarm_fields={@swarm_fields}
      swarm_errors={@swarm_errors}
      swarm_state={@swarm_state}
      swarm_values={@swarm_values}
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
      gateways={@gateways}
      selected_gateway={@selected_gateway}
      adoption_root={@adoption_root}
      managed_root={@managed_root}
      swarm_mode?={@swarm_mode?}
      swarm_fields={@swarm_fields}
      swarm_errors={@swarm_errors}
      daemon_facts={@daemon_facts}
    />
    """
  end

  defp section_content(%{active_section: "backups"} = assigns) do
    ~H"""
    <BackupsSection.section
      backup_target_status={@backup_target_status}
      backup_target_form={@backup_target_form}
      backup_target_kind={@backup_target_kind}
      recovery_key_fingerprint={@recovery_key_fingerprint}
      recovery_key_escrowed?={@recovery_key_escrowed?}
      revealed_recovery_key={@revealed_recovery_key}
    />
    """
  end

  defp section_content(%{active_section: "dns"} = assigns) do
    ~H"""
    <DnsSection.section
      registrar_options={@registrar_options}
      dns_provider_options={@dns_provider_options}
      selected_registrar={@selected_registrar}
      selected_public_dns={@selected_public_dns}
      selected_internal_dns={@selected_internal_dns}
      cloudflare_token_set?={@cloudflare_token_set?}
      acme_token_set?={@acme_token_set?}
      acme_token_source={@acme_token_source}
      namecheap_api_user={@namecheap_api_user}
      namecheap_api_key_set?={@namecheap_api_key_set?}
      namecheap_client_ip={@namecheap_client_ip}
      namecheap_use_sandbox={@namecheap_use_sandbox}
      unifi_host={@unifi_host}
      unifi_api_key_set?={@unifi_api_key_set?}
      unifi_site={@unifi_site}
      unifi_api_version={@unifi_api_version}
      unifi_skip_tls_verify={@unifi_skip_tls_verify}
      host_addresses={@host_addresses}
      dns_publish_address={@dns_publish_address}
      detected_publish_address={@detected_publish_address}
      pihole_url={@pihole_url}
      pihole_api_key_set?={@pihole_api_key_set?}
    />
    """
  end

  defp section_content(%{active_section: "registry"} = assigns) do
    ~H"""
    <RegistrySection.section
      registry_enabled?={@registry_enabled?}
      registry_username={@registry_username}
      registry_password_set?={@registry_password_set?}
      registry_mirror_enabled?={@registry_mirror_enabled?}
      registry_host_ip={@registry_host_ip}
      registry_host={@registry_host}
      registry_mirror_host={@registry_mirror_host}
    />
    """
  end

  defp section_content(%{active_section: "registries"} = assigns) do
    ~H"""
    <RegistriesSection.section
      ghcr_username={@ghcr_username}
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

  defp section_content(%{active_section: "users"} = assigns) do
    ~H"""
    <UsersSection.section users={@users} />
    """
  end

  defp section_content(%{active_section: "danger_zone"} = assigns) do
    ~H"""
    <DangerZoneSection.section
      tls_enforced?={@tls_enforced?}
      sweep_mode={@sweep_mode}
      orphans={@orphans}
    />
    """
  end

  # "general", and any section `switch_section` was handed that is not in `@sections`:
  # it is assigned before `handle_params/3` replaces it with "general".
  defp section_content(assigns) do
    ~H"""
    <GeneralSection.section
      general_form={@general_form}
      instance_name={@instance_name}
      base_domain={@base_domain}
      wildcard_domains={@wildcard_domains}
    />
    """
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

  # Clearing the issuer turns enforcement OFF, which is a legitimate thing to do -- it is
  # how you get back to no-auth -- so an empty issuer passes.
  defp verify_issuer(""), do: :ok
  defp verify_issuer(nil), do: :ok

  defp verify_issuer(issuer) do
    case Homelab.Auth.OidcDiscovery.discover(issuer) do
      {:ok, _discovery} ->
        :ok

      {:error, {:http_error, status}} ->
        {:error,
         "#{issuer}/.well-known/openid-configuration returned HTTP #{status}. " <>
           "Check the issuer is the provider's BASE url."}

      {:error, {:connection_error, _reason}} ->
        {:error,
         "Could not reach #{issuer}. Is the provider up, and resolvable from this container?"}

      {:error, reason} ->
        {:error, "Discovery failed: #{inspect(reason)}"}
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
    assign(socket, :import_existing, Homelab.Deployments.Adoption.existing_adoptions(names))
  end

  defp refresh_existing_adoptions(socket) do
    assign_existing_adoptions(socket, socket.assigns[:import_services] || [])
  end

  defp default_selection(services) do
    existing = Homelab.Deployments.Adoption.existing_adoptions(Enum.map(services, & &1.name))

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
    do: HomelabWeb.ChangesetErrors.to_sentence(changeset)

  defp import_error(reason), do: inspect(reason)

  defp reclaim_error({:service_removal_failed, service_id, reason}) do
    "the Swarm service #{short_id(service_id)} could not be removed (#{inspect(reason)}). " <>
      "Nothing was redeployed — a second container alongside the running task would have " <>
      "put two writers on the same volumes."
  end

  defp reclaim_error({:tasks_still_running, _service_id, ids}) do
    "the service was removed but #{length(ids)} task container(s) are still running. " <>
      "Nothing was redeployed, for the same reason. Retry once Docker has stopped them."
  end

  defp reclaim_error({:redeploy_failed, reason}) do
    "the Swarm service was removed, but the replacement did not start (#{inspect(reason)}). " <>
      "The deployment is no longer stranded — use Redeploy on its page once the cause is fixed."
  end

  defp reclaim_error(:nothing_to_reclaim), do: "it has no workload recorded."
  defp reclaim_error(reason), do: inspect(reason)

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

  # Absent from params → the field was not rendered; leave the stored value alone.
  # Present and blank → the operator cleared it; delete it.
  defp put_setting(params, key) do
    case Map.get(params, key, :absent) do
      :absent ->
        :ok

      value when is_binary(value) ->
        if String.trim(value) == "",
          do: Settings.delete(key),
          else: Settings.set(key, String.trim(value))

      _ ->
        :ok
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

  defp put_secret(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> Settings.set(key, value, encrypt: true)
      _ -> :ok
    end
  end

  # An unchecked box posts nothing — and so does a box inside an `:if`-hidden section.
  # Only write one when its section was actually rendered, or an unrelated save silently
  # flips it (this is what pointed a sandboxed Namecheap registrar at production).
  defp put_checkbox(_params, _key, false), do: :ok
  defp put_checkbox(params, key, true), do: Settings.set(key, params[key] || "false")
end
