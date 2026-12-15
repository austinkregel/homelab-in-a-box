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
         |> put_flash(:error, "Could not update the swarm: #{swarm_error_message(reason)}")}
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

  defp section_content(assigns) do
    case assigns.active_section do
      "general" -> render_general(assigns)
      "authentication" -> render_authentication(assigns)
      "infrastructure" -> render_infrastructure(assigns)
      "backups" -> render_backups(assigns)
      "dns" -> render_dns(assigns)
      "registry" -> render_registry(assigns)
      "registries" -> render_registries(assigns)
      "catalog" -> render_catalog(assigns)
      "import" -> render_import(assigns)
      "users" -> render_users(assigns)
      "danger_zone" -> render_danger_zone(assigns)
      _ -> render_general(assigns)
    end
  end

  defp render_backups(assigns) do
    ~H"""
    <div class="p-4 space-y-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">Backups</h2>

      <div class="rounded-xl border border-base-content/[0.08] bg-base-100 p-5">
        <div class="flex items-start justify-between gap-4 mb-4">
          <div>
            <h3 class="text-sm font-semibold text-base-content">Destination</h3>
            <p class="text-xs text-base-content/60 mt-1 max-w-xl leading-relaxed">
              Where archives are written. A local disk protects a volume; object storage
              is what survives losing this machine.
            </p>
          </div>
          <span
            class={[
              "shrink-0 px-2.5 py-1 rounded-lg text-xs font-medium",
              match?({:ok, _, _}, @backup_target_status) && "bg-success/15 text-success",
              !match?({:ok, _, _}, @backup_target_status) && "bg-warning/15 text-warning"
            ]}
            id="backup-target-status"
          >
            {case @backup_target_status do
              {:ok, module, _} -> module.display_name()
              {:error, _} -> "Not configured"
            end}
          </span>
        </div>

        <.form
          for={@backup_target_form}
          id="backup-target-form"
          phx-submit="save_backup_target"
          class="space-y-4"
        >
          <div class="flex gap-2">
            <button
              :for={{value, label} <- [{"local_disk", "Local disk"}, {"s3", "S3-compatible"}]}
              type="button"
              id={"backup-kind-#{value}"}
              phx-click="select_backup_target_kind"
              phx-value-kind={value}
              class={[
                "px-3 py-1.5 rounded-lg text-sm font-medium transition-colors cursor-pointer border",
                @backup_target_kind == value && "border-primary bg-primary/10 text-primary",
                @backup_target_kind != value &&
                  "border-base-content/[0.12] text-base-content/60 hover:bg-base-content/[0.04]"
              ]}
            >
              {label}
            </button>
          </div>

          <input type="hidden" name="target[kind]" value={@backup_target_kind} />

          <div :if={@backup_target_kind == "local_disk"}>
            <.input
              field={@backup_target_form[:root]}
              type="text"
              label="Backup root"
              placeholder="/srv/homelab/backups"
            />
            <p class="text-xs text-base-content/50 mt-1.5 leading-relaxed">
              An absolute host path, bind-mounted into this container at the same path.
            </p>
          </div>

          <div :if={@backup_target_kind == "s3"} class="grid grid-cols-2 gap-3">
            <.input
              field={@backup_target_form[:s3_endpoint]}
              type="text"
              label="Endpoint"
              placeholder="https://s3.us-west-002.backblazeb2.com"
            />
            <.input field={@backup_target_form[:s3_bucket]} type="text" label="Bucket" />
            <.input
              field={@backup_target_form[:s3_region]}
              type="text"
              label="Region"
              placeholder="us-east-1"
            />
            <.input
              field={@backup_target_form[:s3_prefix]}
              type="text"
              label="Prefix"
              placeholder="homelab"
            />
            <.input field={@backup_target_form[:s3_access_key_id]} type="text" label="Access key" />
            <.input
              field={@backup_target_form[:s3_secret_access_key]}
              type="password"
              label="Secret key"
              placeholder="unchanged"
            />
            <div class="col-span-2">
              <.input
                field={@backup_target_form[:s3_storage_class]}
                type="text"
                label="Storage class"
                placeholder="STANDARD"
              />
              <p class="text-xs text-base-content/50 mt-1.5 leading-relaxed">
                GLACIER_IR or DEEP_ARCHIVE cost less to keep and take hours to read back.
              </p>
            </div>
          </div>

          <div>
            <.input
              field={@backup_target_form[:compression]}
              type="select"
              label="Compression"
              options={[{"gzip", "gzip"}, {"None", "none"}]}
            />
            <p class="text-xs text-base-content/50 mt-1.5 leading-relaxed">
              Already-compressed libraries (FLAC, MP4) will not shrink, so gzip costs CPU
              for nothing on those.
            </p>
          </div>

          <button
            type="submit"
            id="save-backup-target"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:shadow-md transition-all cursor-pointer"
          >
            Save destination
          </button>
        </.form>
      </div>

      <div class="rounded-xl border border-base-content/[0.08] bg-base-100 p-5">
        <div class="flex items-start justify-between gap-4 mb-3">
          <div>
            <h3 class="text-sm font-semibold text-base-content">Recovery key</h3>
            <p class="text-xs text-base-content/60 mt-1 max-w-xl leading-relaxed">
              Every backup and the instance bundle are encrypted under this key. It exists
              nowhere but this machine — store it in a password manager, with the bundle
              location, and you can rebuild this instance on new hardware from the two.
            </p>
          </div>
          <span
            :if={@recovery_key_fingerprint}
            class={[
              "shrink-0 px-2.5 py-1 rounded-lg text-xs font-medium",
              @recovery_key_escrowed? && "bg-success/15 text-success",
              !@recovery_key_escrowed? && "bg-warning/15 text-warning"
            ]}
          >
            {if @recovery_key_escrowed?, do: "Stored off this machine", else: "Not yet stored"}
          </span>
        </div>

        <div :if={is_nil(@recovery_key_fingerprint)} class="mt-4">
          <p class="text-sm text-base-content/70 mb-3">
            No recovery key yet. Generating one takes a moment and does not touch existing data.
          </p>
          <button
            type="button"
            id="generate-recovery-key"
            phx-click="generate_recovery_key"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:shadow-md transition-all cursor-pointer"
          >
            Generate recovery key
          </button>
        </div>

        <div :if={@recovery_key_fingerprint} class="mt-4 space-y-4">
          <div class="flex items-center gap-2 text-xs">
            <span class="text-base-content/50">Fingerprint</span>
            <code class="px-2 py-0.5 rounded bg-base-content/[0.06] font-mono text-base-content/80">
              {@recovery_key_fingerprint}
            </code>
          </div>

          <div :if={is_nil(@revealed_recovery_key)}>
            <button
              type="button"
              id="reveal-recovery-key"
              phx-click="reveal_recovery_key"
              class="px-4 py-2 rounded-lg border border-base-content/[0.12] text-sm font-medium text-base-content hover:bg-base-content/[0.04] transition-colors cursor-pointer"
            >
              Reveal recovery key
            </button>
          </div>

          <div :if={@revealed_recovery_key} class="space-y-3">
            <code
              id="recovery-key-value"
              class="block px-4 py-3 rounded-lg bg-base-content/[0.06] font-mono text-sm text-base-content break-all leading-relaxed select-all"
            >
              {@revealed_recovery_key}
            </code>
            <div class="flex items-center gap-2">
              <button
                :if={!@recovery_key_escrowed?}
                type="button"
                id="confirm-recovery-key-escrow"
                phx-click="confirm_recovery_key_escrow"
                class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:shadow-md transition-all cursor-pointer"
              >
                I've stored it safely
              </button>
              <button
                type="button"
                id="hide-recovery-key"
                phx-click="hide_recovery_key"
                class="px-4 py-2 rounded-lg border border-base-content/[0.12] text-sm font-medium text-base-content hover:bg-base-content/[0.04] transition-colors cursor-pointer"
              >
                Hide
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp render_general(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">General</h2>
      <.form
        for={@general_form}
        id="general-form"
        phx-submit="save_general"
        class="space-y-4 max-w-md"
      >
        <div>
          <.input
            name="general[instance_name]"
            value={@instance_name}
            type="text"
            label="Instance Name"
            placeholder="My Homelab"
          />
        </div>
        <div>
          <.input
            name="general[base_domain]"
            value={@base_domain}
            type="text"
            label="Base Domain"
            placeholder="lab.example.com"
          />
        </div>
        <div>
          <.input
            name="general[wildcard_domains]"
            value={@wildcard_domains}
            type="text"
            label="Additional wildcard certificates"
            placeholder="*.example.com, *.lab.example.com"
          />
          <p class="mt-1.5 text-xs text-base-content/60">
            Comma-separated. A route exactly one label under any of these reuses that
            wildcard instead of requesting a certificate of its own.
            <span class="font-mono">*.{@base_domain}</span>
            is always included. Each entry needs your DNS token to have authority over that
            zone, since the wildcard is issued over a DNS-01 challenge.
          </p>
        </div>
        <.button
          type="submit"
          label="Save"
          class="px-5 py-2.5 rounded-lg bg-primary text-primary-content text-sm font-semibold shadow-md shadow-primary/25 hover:shadow-lg hover:shadow-primary/30 transition-all cursor-pointer"
        />
      </.form>
    </div>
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

  defp render_authentication(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">Authentication</h2>

      <div class="rounded-lg border border-warning/20 bg-warning/10 px-3 py-2.5 mb-4 max-w-md">
        <p class="text-[11px] text-base-content/70 leading-snug">
          Setting an issuer and client ID turns OIDC enforcement ON for every route. If the
          provider is unreachable or the client is wrong, the only way back in is
          <strong>break-glass</strong>
          — arm it before you save, or you can be locked out of
          the page that would fix this. Discovery is checked on save for exactly that reason.
        </p>
      </div>

      <.form
        for={%{}}
        as={:oidc}
        id="oidc-form"
        phx-submit="save_oidc"
        class="space-y-4 max-w-md"
      >
        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1.5">OIDC Issuer URL</label>
          <input
            type="url"
            name="oidc[issuer]"
            value={@oidc_issuer}
            placeholder="https://auth.example.com"
            class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3"
          />
          <p class="text-[10px] text-base-content/40 mt-1">
            The base URL only. Discovery appends <code>/.well-known/openid-configuration</code>
            itself, so don't include it.
          </p>
        </div>
        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1.5">Client ID</label>
          <input
            type="text"
            name="oidc[client_id]"
            value={@oidc_client_id}
            class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3"
          />
        </div>
        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1.5">Client Secret</label>
          <input
            type="password"
            name="oidc[client_secret]"
            value=""
            placeholder={
              if @oidc_client_secret_placeholder != "", do: "•••••••• (unchanged)", else: "secret"
            }
            class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3"
          />
          <p class="text-[10px] text-base-content/40 mt-1">
            Stored encrypted. Leave blank to keep the existing one.
          </p>
        </div>

        <div class="rounded-lg bg-base-200/60 px-3 py-2">
          <p class="text-[10px] text-base-content/50 leading-snug">
            Register this exact redirect URI with the provider — OIDC compares it
            byte-for-byte:
          </p>
          <code class="text-[11px] font-mono text-base-content break-all">
            {@oidc_redirect_uri}
          </code>
        </div>

        <div
          :if={@oidc_check}
          class={[
            "rounded-lg px-3 py-2 text-xs",
            if(@oidc_check.ok?,
              do: "border border-success/20 bg-success/5 text-success",
              else: "border border-error/20 bg-error/5 text-error"
            )
          ]}
        >
          {@oidc_check.message}
        </div>

        <div class="flex gap-3">
          <.button
            type="submit"
            label="Save"
            class="px-4 py-2.5 rounded-lg bg-primary text-primary-content text-sm font-medium"
          />
          <button
            type="button"
            phx-click="test_oidc"
            class="px-4 py-2.5 rounded-lg text-sm font-medium text-base-content/60 hover:text-base-content hover:bg-base-content/5 transition-colors cursor-pointer"
          >
            Test discovery
          </button>
        </div>
      </.form>

      <div class="mt-8 pt-6 border-t border-base-content/5">
        <h3 class="text-sm font-semibold text-base-content mb-1.5">Forward authentication</h3>
        <p class="text-xs text-base-content/50 mb-4 max-w-md leading-snug">
          The endpoint Traefik asks about each request on a route set to <strong>Reverse proxy — SSO</strong>. This is a separate component from the
          OIDC provider above: it answers a subrequest with 200 or 401 from a session
          cookie, which an OIDC authorization server does not do on its own.
        </p>

        <.form
          for={%{}}
          as={:forward_auth}
          id="forward-auth-form"
          phx-submit="save_forward_auth"
          class="space-y-3 max-w-md"
        >
          <div>
            <input
              type="text"
              name="forward_auth[forward_auth_address]"
              value={@forward_auth_address}
              placeholder={Homelab.Config.default_forward_auth_address()}
              class="w-full rounded-lg bg-base-200 border-0 text-sm font-mono text-base-content py-2.5 px-3 placeholder:text-base-content/25 focus:ring-2 focus:ring-primary/50"
            />
            <p class="text-[10px] text-base-content/40 mt-1">
              Blank restores the default shown above. Traefik fails closed on an
              unreachable endpoint, so a route set to SSO returns 502/500 rather than
              serving unauthenticated traffic.
            </p>
          </div>

          <.button
            type="submit"
            label="Save"
            class="px-4 py-2.5 rounded-lg bg-primary text-primary-content text-sm font-medium"
          />
        </.form>
      </div>
    </div>
    """
  end

  defp render_infrastructure(assigns) do
    ~H"""
    <div class="p-4 space-y-5">
      <div>
        <h2 class="text-lg font-semibold text-base-content mb-4">Docker Connection</h2>
        <div class="space-y-4 max-w-md">
          <div>
            <label class="block text-sm font-medium text-base-content/70 mb-1.5">Socket Path</label>
            <input
              type="text"
              value={@docker_socket_path}
              readonly
              class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content/70 py-2.5 px-3 font-mono"
            />
          </div>
          <div>
            <label class="block text-sm font-medium text-base-content/70 mb-1.5">
              Connection Status
            </label>
            <%= case @docker_version_info do %>
              <% {:ok, info} -> %>
                <div class="rounded-lg border border-success/20 bg-success/5 p-4">
                  <div class="flex items-center gap-2 text-success font-medium mb-2">
                    <.icon name="hero-check-circle" class="size-5" />
                    <span>Connected</span>
                  </div>
                  <p class="text-sm text-base-content/70">
                    Version: {info["Version"] || info["ApiVersion"] || "—"}
                  </p>
                </div>
              <% {:error, reason} -> %>
                <div class="rounded-lg border border-error/20 bg-error/5 p-4">
                  <div class="flex items-center gap-2 text-error font-medium">
                    <.icon name="hero-x-mark" class="size-5" />
                    <span>Disconnected</span>
                  </div>
                  <p class="text-sm text-base-content/70 mt-1">{inspect(reason)}</p>
                </div>
            <% end %>
          </div>
        </div>
      </div>

      <hr class="border-base-content/[0.06]" />

      {if @swarm_mode?, do: render_swarm_cluster(assigns), else: render_engine_daemon(assigns)}

      <hr class="border-base-content/[0.06]" />

      <div>
        <h2 class="text-lg font-semibold text-base-content mb-2">Container Orchestrator</h2>
        <p class="text-sm text-base-content/50 mb-4">
          Controls how containers are managed and deployed.
        </p>
        <div class="space-y-2 max-w-md">
          <button
            :for={mod <- @orchestrators}
            type="button"
            phx-click="save_orchestrator"
            phx-value-driver={mod.driver_id()}
            class={[
              "w-full text-left rounded-lg border p-4 transition-all cursor-pointer",
              if(@selected_orchestrator == mod.driver_id(),
                do: "border-primary bg-primary/5 ring-1 ring-primary/20",
                else: "border-base-content/10 hover:border-base-content/20 bg-base-100"
              )
            ]}
          >
            <div class="flex items-center gap-3">
              <div class={[
                "w-4 h-4 rounded-full border-2 flex items-center justify-center shrink-0",
                if(@selected_orchestrator == mod.driver_id(),
                  do: "border-primary",
                  else: "border-base-content/20"
                )
              ]}>
                <div
                  :if={@selected_orchestrator == mod.driver_id()}
                  class="w-2 h-2 rounded-full bg-primary"
                >
                </div>
              </div>
              <div>
                <p class="text-sm font-medium text-base-content">{mod.display_name()}</p>
                <p class="text-xs text-base-content/50 mt-0.5">{mod.description()}</p>
              </div>
            </div>
          </button>
        </div>
      </div>

      <div>
        <h2 class="text-lg font-semibold text-base-content mb-2">Reverse Proxy</h2>
        <p class="text-sm text-base-content/50 mb-4">
          Routes traffic to deployed apps via their domains on ports 80/443.
        </p>
        <div class="space-y-2 max-w-md">
          <button
            :for={mod <- @gateways}
            type="button"
            phx-click="save_gateway"
            phx-value-driver={mod.driver_id()}
            class={[
              "w-full text-left rounded-lg border p-4 transition-all cursor-pointer",
              if(@selected_gateway == mod.driver_id(),
                do: "border-primary bg-primary/5 ring-1 ring-primary/20",
                else: "border-base-content/10 hover:border-base-content/20 bg-base-100"
              )
            ]}
          >
            <div class="flex items-center gap-3">
              <div class={[
                "w-4 h-4 rounded-full border-2 flex items-center justify-center shrink-0",
                if(@selected_gateway == mod.driver_id(),
                  do: "border-primary",
                  else: "border-base-content/20"
                )
              ]}>
                <div
                  :if={@selected_gateway == mod.driver_id()}
                  class="w-2 h-2 rounded-full bg-primary"
                >
                </div>
              </div>
              <div>
                <p class="text-sm font-medium text-base-content">{mod.display_name()}</p>
                <p class="text-xs text-base-content/50 mt-0.5">{mod.description()}</p>
              </div>
            </div>
          </button>
        </div>
      </div>

      <div>
        <h2 class="text-lg font-semibold text-base-content mb-2">Storage roots</h2>
        <p class="text-sm text-base-content/50 mb-4">
          Where migration reads from and writes to. Set these to match your host's disk layout
          <em>before</em>
          importing an existing stack. (Also settable via the <code>HOMELAB_ADOPTION_ROOT</code>
          / <code>HOMELAB_MANAGED_ROOT</code>
          env vars; a value saved here wins.)
        </p>
        <.form
          for={%{}}
          id="storage-roots-form"
          phx-submit="save_storage_roots"
          class="space-y-4 max-w-md"
        >
          <div>
            <label class="block text-sm font-medium text-base-content/70 mb-1.5">
              Adoption root
            </label>
            <input
              type="text"
              name="storage[adoption_root]"
              value={@adoption_root}
              placeholder="/home/you/homelab"
              class="w-full rounded-lg border border-base-content/15 bg-base-100 px-3 py-2 text-sm font-mono"
            />
            <p class="text-xs text-base-content/40 mt-1">
              Only bind mounts under this path are discoverable for import.
            </p>
          </div>
          <div>
            <label class="block text-sm font-medium text-base-content/70 mb-1.5">
              Managed root
            </label>
            <input
              type="text"
              name="storage[managed_root]"
              value={@managed_root}
              placeholder="/home/you/homelab-managed"
              class="w-full rounded-lg border border-base-content/15 bg-base-100 px-3 py-2 text-sm font-mono"
            />
            <p class="text-xs text-base-content/40 mt-1">
              Local disk (with headroom) where plane-managed volumes physically live. Not a network mount.
            </p>
          </div>
          <button
            type="submit"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:bg-primary/90 cursor-pointer"
          >
            Save storage roots
          </button>
        </.form>
      </div>
    </div>
    """
  end

  defp render_swarm_cluster(assigns) do
    ~H"""
    <div>
      <h2 class="text-lg font-semibold text-base-content mb-2">Swarm cluster</h2>
      <p class="text-sm text-base-content/50 mb-4">
        Settings that apply to the whole cluster — every node and every service — rather than to
        one deployment. They are stored by Swarm itself, not by this app.
      </p>

      <%= case @swarm_state do %>
        <% {:ok, state} -> %>
          <div class="space-y-5">
            <%!-- What the cluster actually is right now --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4">
              <h3 class="text-sm font-semibold text-base-content mb-3">Cluster facts</h3>
              <dl class="grid grid-cols-2 sm:grid-cols-3 gap-x-4 gap-y-3 text-xs">
                <div>
                  <dt class="text-base-content/50">Nodes</dt>
                  <dd class="font-medium text-base-content">{state.facts.nodes || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Managers</dt>
                  <dd class="font-medium text-base-content">{state.facts.managers || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Workers</dt>
                  <dd class="font-medium text-base-content">
                    {worker_count(state.facts)}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">This node</dt>
                  <dd class="font-medium text-base-content">
                    {if state.facts.is_manager, do: "Manager", else: "Worker"}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Docker version</dt>
                  <dd class="font-medium text-base-content">
                    {state.facts.server_version || "—"}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Cluster name</dt>
                  <dd class="font-medium text-base-content">{state.facts.name || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Created</dt>
                  <dd class="font-medium text-base-content">
                    {format_timestamp(state.facts.created_at)}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Last changed</dt>
                  <dd class="font-medium text-base-content">
                    {format_timestamp(state.facts.updated_at)}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Spec version</dt>
                  <dd class="font-medium text-base-content font-mono">
                    {state.facts.version_index || "—"}
                  </dd>
                </div>
                <div class="col-span-2 sm:col-span-3">
                  <dt class="text-base-content/50">Swarm ID</dt>
                  <dd class="font-mono text-base-content/70 break-all">
                    {state.facts.swarm_id || "—"}
                  </dd>
                </div>
              </dl>
              <p
                :if={state.facts.root_rotation_in_progress}
                class="mt-3 text-xs text-warning"
              >
                A root CA rotation is in progress. Wait for it to finish before changing
                certificate settings.
              </p>
            </div>

            <%!-- The safe levers --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4">
              <h3 class="text-sm font-semibold text-base-content mb-1">Safe to change</h3>
              <p class="text-xs text-base-content/50 mb-4">
                Each of these has a sane default, takes effect without restarting anything, and can
                be set back if you don't like it.
              </p>
              <.form for={%{}} id="swarm-settings-form" phx-submit="save_swarm_settings">
                <div class="space-y-5">
                  <div :for={field <- @swarm_fields}>
                    <label class="block text-sm font-medium text-base-content/80 mb-1">
                      {field.label}
                    </label>
                    <p class="text-xs text-base-content/60 mb-1">{field.what}</p>
                    <p class="text-xs text-base-content/40 mb-2">{field.tradeoff}</p>
                    <div class="flex items-center gap-2 max-w-xs">
                      <input
                        type="number"
                        name={"swarm[#{field.param}]"}
                        value={Map.get(@swarm_values, field.param)}
                        min={field.min}
                        max={field.max}
                        step="1"
                        class={[
                          "w-32 rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50",
                          Map.has_key?(@swarm_errors, field.key) && "ring-2 ring-error"
                        ]}
                      />
                      <span class="text-xs text-base-content/50">{field.unit}</span>
                    </div>
                    <p class="text-xs text-base-content/40 mt-1">
                      Docker's default: {field.default}
                    </p>
                    <p
                      :if={Map.has_key?(@swarm_errors, field.key)}
                      class="text-xs text-error mt-1"
                    >
                      {Map.get(@swarm_errors, field.key)}
                    </p>
                  </div>
                  <button
                    type="submit"
                    class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:bg-primary/90 cursor-pointer"
                  >
                    Save cluster settings
                  </button>
                </div>
              </.form>
            </div>

            <%!-- The levers we refuse to hand over, and why --%>
            <div class="rounded-lg border border-warning/20 bg-warning/5 p-4">
              <h3 class="text-sm font-semibold text-base-content mb-1">
                Not editable here — and why
              </h3>
              <p class="text-xs text-base-content/60 mb-4">
                These exist, and they are shown so you know what they are set to. Getting any of
                them wrong can take the cluster down in a way a web form cannot help you undo, so
                they are read-only on purpose.
              </p>
              <div class="space-y-3">
                <div :for={locked <- state.locked} class="text-xs">
                  <div class="flex items-baseline justify-between gap-3">
                    <span class="font-semibold text-base-content">{locked.label}</span>
                    <span class="font-mono text-base-content/70 shrink-0">{locked.value}</span>
                  </div>
                  <p class="text-base-content/50 mt-0.5">{locked.why}</p>
                </div>
              </div>
            </div>
          </div>
        <% {:error, :not_in_swarm} -> %>
          <div class="rounded-lg border border-warning/20 bg-warning/5 p-4 text-sm">
            <p class="font-medium text-base-content mb-1">This node is not in a swarm.</p>
            <p class="text-xs text-base-content/60">
              Docker Swarm is selected as the orchestrator, but the daemon has not joined a swarm,
              so there are no cluster settings to show. Run <code>docker swarm init</code>
              on this host, or switch the orchestrator below to Docker Engine.
            </p>
          </div>
        <% {:error, :not_a_manager} -> %>
          <div class="rounded-lg border border-warning/20 bg-warning/5 p-4 text-sm">
            <p class="font-medium text-base-content mb-1">This node is a worker.</p>
            <p class="text-xs text-base-content/60">
              Only manager nodes can read or change cluster settings. Open this page on a manager,
              or promote this node.
            </p>
          </div>
        <% {:error, reason} -> %>
          <div class="rounded-lg border border-error/20 bg-error/5 p-4 text-sm">
            <p class="font-medium text-base-content mb-1">Could not read the cluster.</p>
            <p class="text-xs text-base-content/60">{swarm_error_message(reason)}</p>
          </div>
      <% end %>
    </div>
    """
  end

  defp render_engine_daemon(assigns) do
    ~H"""
    <div>
      <h2 class="text-lg font-semibold text-base-content mb-2">Docker Engine daemon</h2>
      <p class="text-sm text-base-content/50 mb-4">
        Standalone Docker Engine, so there is no cluster to configure. The daemon's own settings
        are not changeable over the Docker API at all — they live in
        <code>/etc/docker/daemon.json</code>
        on the host and only take effect when the daemon restarts. Everything below is read-only
        for that reason; there is nothing here we could honestly offer you a form for.
      </p>

      <%= case @daemon_facts do %>
        <% {:ok, facts} -> %>
          <div class="space-y-5">
            <div class="rounded-lg border border-base-content/[0.06] p-4">
              <h3 class="text-sm font-semibold text-base-content mb-3">Daemon facts</h3>
              <dl class="grid grid-cols-2 sm:grid-cols-3 gap-x-4 gap-y-3 text-xs">
                <div>
                  <dt class="text-base-content/50">Version</dt>
                  <dd class="font-medium text-base-content">{facts.server_version || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Storage driver</dt>
                  <dd class="font-medium text-base-content font-mono">
                    {facts.storage_driver || "—"}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Logging driver</dt>
                  <dd class="font-medium text-base-content font-mono">
                    {facts.logging_driver || "—"}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Cgroup driver</dt>
                  <dd class="font-medium text-base-content font-mono">
                    {facts.cgroup_driver || "—"} (v{facts.cgroup_version || "?"})
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">CPUs</dt>
                  <dd class="font-medium text-base-content">{facts.cpus || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Total memory</dt>
                  <dd class="font-medium text-base-content">
                    {DaemonFacts.format_memory(facts.memory_bytes)}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Containers</dt>
                  <dd class="font-medium text-base-content">
                    {facts.containers_running || 0} running / {facts.containers || 0} total
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Images</dt>
                  <dd class="font-medium text-base-content">{facts.images || 0}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Operating system</dt>
                  <dd class="font-medium text-base-content">{facts.operating_system || "—"}</dd>
                </div>
                <div class="col-span-2 sm:col-span-3">
                  <dt class="text-base-content/50">Docker root directory</dt>
                  <dd class="font-mono text-base-content/70 break-all">
                    {facts.docker_root_dir || "—"}
                  </dd>
                </div>
              </dl>
            </div>

            <div class={[
              "rounded-lg border p-4 text-xs",
              if(facts.live_restore,
                do: "border-success/20 bg-success/5",
                else: "border-warning/20 bg-warning/5"
              )
            ]}>
              <p class="text-sm font-semibold text-base-content mb-1">
                Live restore: {if facts.live_restore, do: "on", else: "off"}
              </p>
              <p :if={facts.live_restore} class="text-base-content/60">
                Containers keep running when the Docker daemon restarts — an upgrade or a daemon
                crash will not take your services down with it.
              </p>
              <p :if={!facts.live_restore} class="text-base-content/60">
                Every container on this host stops when the Docker daemon restarts, including for a
                routine <code>apt upgrade</code>
                of Docker itself. Turn it on by adding <code>{"{\"live-restore\": true}"}</code>
                to <code>/etc/docker/daemon.json</code>
                and restarting the daemon once. (Not settable from here — the API has no endpoint
                for it.)
              </p>
            </div>

            <div
              :if={facts.warnings != []}
              class="rounded-lg border border-warning/20 bg-warning/5 p-4"
            >
              <h3 class="text-sm font-semibold text-base-content mb-2">Daemon warnings</h3>
              <p class="text-xs text-base-content/50 mb-2">
                Reported by Docker itself. Usually about kernel features it wanted and did not find.
              </p>
              <ul class="list-disc list-inside space-y-1">
                <li :for={warning <- facts.warnings} class="text-xs text-base-content/70">
                  {warning}
                </li>
              </ul>
            </div>
          </div>
        <% {:error, reason} -> %>
          <div class="rounded-lg border border-error/20 bg-error/5 p-4 text-sm">
            <p class="font-medium text-base-content mb-1">Could not read the daemon.</p>
            <p class="text-xs text-base-content/60">{swarm_error_message(reason)}</p>
          </div>
      <% end %>
    </div>
    """
  end

  defp worker_count(%{nodes: nodes, managers: managers})
       when is_integer(nodes) and is_integer(managers),
       do: nodes - managers

  defp worker_count(_), do: "—"

  # Docker timestamps are RFC3339 with nanosecond precision, which DateTime.from_iso8601/1
  # parses fine but nobody wants to read. Show the minute and drop the rest.
  defp format_timestamp(nil), do: "—"

  defp format_timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%Y-%m-%d %H:%M")
      _ -> value
    end
  end

  defp format_timestamp(_), do: "—"

  defp swarm_error_message({:docker_unavailable, reason}),
    do: "The Docker daemon could not be reached (#{inspect(reason)})."

  defp swarm_error_message(:not_in_swarm), do: "This node is not part of a swarm."
  defp swarm_error_message(:not_a_manager), do: "This node is not a swarm manager."

  defp swarm_error_message(:missing_swarm_version),
    do: "Docker did not report a spec version, so the change could not be applied safely."

  defp swarm_error_message({:http_error, status, body}),
    do: "Docker rejected the change (HTTP #{status}): #{docker_message(body)}"

  defp swarm_error_message({:connection_error, reason}),
    do: "The Docker daemon could not be reached (#{inspect(reason)})."

  defp swarm_error_message(other), do: inspect(other)

  defp docker_message(%{"message" => message}) when is_binary(message), do: message
  defp docker_message(body) when is_binary(body), do: body
  defp docker_message(body), do: inspect(body)

  defp render_dns(assigns) do
    ~H"""
    <div class="p-4 space-y-6">
      <%!-- `phx-change` was missing entirely, so the three `:if`-gated credential blocks
            below (Cloudflare token, the Namecheap fields, the internal-DNS fields) never
            appeared until AFTER a save reloaded the section. The operator's first save
            therefore set a registrar with no credentials, and was told it worked. --%>
      <.form
        for={%{}}
        id="dns-settings-form"
        phx-change="dns_selection_changed"
        phx-submit="save_dns"
        class="space-y-6"
      >
        <%!-- Registrar --%>
        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">Domain Registrar</h2>
          <p class="text-sm text-base-content/50 mb-4">
            Sync your domain list from a registrar to automatically create DNS zones.
          </p>
          <div class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Registrar Provider
              </label>
              <select
                name="dns[registrar]"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              >
                <option value="">None</option>
                <option
                  :for={mod <- @registrar_options}
                  value={mod.driver_id()}
                  selected={@selected_registrar == mod.driver_id()}
                >
                  {mod.display_name()}
                </option>
              </select>
            </div>
            <div :if={@selected_registrar == "cloudflare"}>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Cloudflare API Token
              </label>
              <input
                type="password"
                name="dns[cloudflare_api_token]"
                placeholder={if(@cloudflare_token_set?, do: "••••••••", else: "Enter API token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
              <p class="text-xs text-base-content/35 mt-1">
                Used for both registrar sync and public DNS record management.
              </p>
              <%!-- A blank secret field means "unchanged" (the value is never rendered),
                    so this is the only way to actually remove a stored credential —
                    including one already revoked at the provider. --%>
              <button
                :if={@cloudflare_token_set?}
                type="button"
                phx-click="clear_setting"
                phx-value-key="cloudflare_api_token"
                data-confirm="Remove the stored Cloudflare API token?"
                class="mt-1 text-xs text-error/70 hover:text-error transition-colors cursor-pointer"
              >
                Clear stored token
              </button>
            </div>

            <div :if={@selected_registrar == "namecheap"} class="space-y-3">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                  API Username
                </label>
                <input
                  type="text"
                  name="dns[namecheap_api_user]"
                  value={@namecheap_api_user}
                  placeholder="Your Namecheap username"
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                  API Key
                </label>
                <input
                  type="password"
                  name="dns[namecheap_api_key]"
                  placeholder={
                    if(@namecheap_api_key_set?, do: "••••••••", else: "Enter Namecheap API key")
                  }
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                  Whitelisted Client IP
                </label>
                <input
                  type="text"
                  name="dns[namecheap_client_ip]"
                  value={@namecheap_client_ip}
                  placeholder="e.g. 203.0.113.5"
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
                />
                <p class="text-xs text-base-content/35 mt-1">
                  The IP address whitelisted in your Namecheap API settings.
                </p>
              </div>
              <label class="flex items-center gap-2 cursor-pointer">
                <input
                  type="checkbox"
                  name="dns[namecheap_use_sandbox]"
                  value="true"
                  checked={@namecheap_use_sandbox == "true"}
                  class="rounded border-base-content/20"
                />
                <span class="text-sm text-base-content/60">
                  Use sandbox API (for testing)
                </span>
              </label>
            </div>
          </div>
        </div>

        <hr class="border-base-content/[0.06]" />

        <%!-- Public DNS --%>
        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">Public DNS Provider</h2>
          <p class="text-sm text-base-content/50 mb-4">
            Manages external DNS records so your domains resolve from the internet.
          </p>
          <div class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Provider
              </label>
              <select
                name="dns[public_dns_provider]"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              >
                <option value="">None</option>
                <option
                  :for={mod <- Enum.filter(@dns_provider_options, &(&1.scope() == :public))}
                  value={mod.driver_id()}
                  selected={@selected_public_dns == mod.driver_id()}
                >
                  {mod.display_name()}
                </option>
              </select>
            </div>
            <div :if={@selected_public_dns == "cloudflare" and @selected_registrar != "cloudflare"}>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Cloudflare API Token
              </label>
              <input
                type="password"
                name="dns[cloudflare_api_token]"
                placeholder={if(@cloudflare_token_set?, do: "••••••••", else: "Enter API token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
              <p class="text-xs text-base-content/35 mt-1">
                Required to create and manage DNS records via the Cloudflare API.
              </p>
            </div>
            <p
              :if={@selected_public_dns == "cloudflare" and @selected_registrar == "cloudflare"}
              class="text-xs text-base-content/50"
            >
              Using the Cloudflare API token configured in the registrar section above.
            </p>
          </div>
        </div>

        <hr class="border-base-content/[0.06]" />

        <%!-- TLS / ACME --%>
        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">TLS Certificates</h2>
          <p class="text-sm text-base-content/50 mb-4">
            The reverse proxy requests a wildcard <code>*.{Homelab.Config.base_domain()}</code>
            certificate from Let's Encrypt over the DNS-01 challenge, using Cloudflare.
            Without a token it is never provisioned and nothing is reachable by name.
          </p>

          <div class={[
            "rounded-lg border p-4 mb-4",
            @acme_token_source && "border-success/20 bg-success/5",
            is_nil(@acme_token_source) && "border-warning/20 bg-warning/5"
          ]}>
            <div class="flex items-center gap-2 mb-1">
              <.icon
                name={
                  if(@acme_token_source,
                    do: "hero-check-circle-solid",
                    else: "hero-exclamation-triangle-solid"
                  )
                }
                class={[
                  "size-4",
                  @acme_token_source && "text-success",
                  is_nil(@acme_token_source) && "text-warning"
                ]}
              />
              <span class="text-sm font-medium text-base-content">
                {acme_source_label(@acme_token_source)}
              </span>
            </div>
            <p class="text-xs text-base-content/50">
              {acme_source_detail(@acme_token_source)}
            </p>
          </div>

          <div class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                ACME DNS API Token
              </label>
              <input
                type="password"
                name="dns[acme_dns_api_token]"
                placeholder={if(@acme_token_set?, do: "••••••••", else: "Leave blank to reuse")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
              <p class="text-xs text-base-content/35 mt-1">
                Optional. Needs <code>Zone:Read</code>
                and <code>Zone:DNS:Edit</code>. Set this only when the
                Cloudflare token above cannot edit DNS records — a registrar-only token
                is often read-only, and Let's Encrypt will reject it.
              </p>
              <button
                :if={@acme_token_set?}
                type="button"
                id="clear-acme-dns-api-token"
                phx-click="clear_setting"
                phx-value-key="acme_dns_api_token"
                class="text-xs text-error/70 hover:text-error mt-1.5 transition-colors"
              >
                Clear
              </button>
            </div>
          </div>
        </div>

        <hr class="border-base-content/[0.06]" />

        <%!-- Internal DNS --%>
        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">Internal DNS Provider</h2>
          <p class="text-sm text-base-content/50 mb-4">
            Manages LAN DNS records so your services resolve internally without hairpin NAT.
          </p>
          <div class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Provider
              </label>
              <select
                name="dns[internal_dns_provider]"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              >
                <option value="">None</option>
                <option
                  :for={mod <- Enum.filter(@dns_provider_options, &(&1.scope() == :internal))}
                  value={mod.driver_id()}
                  selected={@selected_internal_dns == mod.driver_id()}
                >
                  {mod.display_name()}
                </option>
              </select>
            </div>

            <%!-- UniFi settings --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4 space-y-3">
              <h3 class="text-sm font-semibold text-base-content flex items-center gap-2">
                <.icon name="hero-wifi" class="size-4 text-primary" /> UniFi Network
              </h3>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  Controller URL
                </label>
                <input
                  type="url"
                  name="dns[unifi_host]"
                  value={@unifi_host}
                  placeholder="https://192.168.1.1"
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  API Key
                </label>
                <input
                  type="password"
                  name="dns[unifi_api_key]"
                  placeholder={if(@unifi_api_key_set?, do: "••••••••", else: "UniFi API key")}
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div class="grid grid-cols-2 gap-3">
                <div>
                  <label class="block text-xs font-medium text-base-content/60 mb-1">Site</label>
                  <input
                    type="text"
                    name="dns[unifi_site]"
                    value={@unifi_site}
                    placeholder="default"
                    class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                  />
                </div>
                <div>
                  <label class="block text-xs font-medium text-base-content/60 mb-1">
                    API Version
                  </label>
                  <select
                    name="dns[unifi_api_version]"
                    class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                  >
                    <option value="auto" selected={@unifi_api_version == "auto"}>
                      Auto-detect
                    </option>
                    <option value="new" selected={@unifi_api_version == "new"}>
                      New (10.1+)
                    </option>
                    <option value="legacy" selected={@unifi_api_version == "legacy"}>
                      Legacy (8.x+)
                    </option>
                  </select>
                </div>
              </div>
              <label class="flex items-center gap-2 cursor-pointer">
                <input
                  type="checkbox"
                  name="dns[unifi_skip_tls_verify]"
                  value="true"
                  checked={@unifi_skip_tls_verify == "true"}
                  class="rounded border-base-content/20"
                />
                <span class="text-xs text-base-content/60">
                  Skip TLS verification (for self-signed certs)
                </span>
              </label>
            </div>

            <%!-- Which of this host's addresses every A record points at. Offered as a
                  choice rather than detected, because a multi-homed host has no single
                  right answer: sending clients to the LAN, a VPN or a management network
                  is a decision about the network, not a fact about it. Interfaces are
                  named because `192.168.0.0/22` and `10.244.0.0/16` do not say which is
                  which, and that is the whole distinction being made. --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4 space-y-3">
              <h3 class="text-sm font-semibold text-base-content flex items-center gap-2">
                <.icon name="hero-map-pin" class="size-4 text-primary" /> Record address
              </h3>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  Point records at
                </label>
                <select
                  id="dns-publish-address"
                  name={"dns[#{Homelab.Networking.publish_address_setting()}]"}
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                >
                  <option value="" selected={@dns_publish_address in [nil, ""]}>
                    Detect automatically{if @detected_publish_address,
                      do: " — #{@detected_publish_address}",
                      else: ""}
                  </option>
                  <option
                    :for={address <- @host_addresses}
                    value={address.address}
                    selected={@dns_publish_address == address.address}
                  >
                    {address.interface} — {address.address} ({address.cidr})
                  </option>
                </select>
                <p class="text-[11px] text-base-content/40 mt-1 leading-relaxed">
                  Every app's A record resolves to this. Docker's own bridges are left out —
                  nothing outside this host can reach one.
                </p>
                <%!-- A stored address the host no longer holds resolves to nothing, so
                      `host_ip/0` falls back to detection. Say so, or the page shows a
                      selection that is not what is being published. --%>
                <p
                  :if={@dns_publish_address not in [nil, ""] and stale_publish_address?(assigns)}
                  class="text-[11px] text-warning mt-1 leading-relaxed"
                >
                  {@dns_publish_address} is not on this host any more — records are using {@detected_publish_address ||
                    "no address"} until you pick another.
                </p>
              </div>
            </div>

            <%!-- Pi-hole settings --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4 space-y-3">
              <h3 class="text-sm font-semibold text-base-content flex items-center gap-2">
                <.icon name="hero-shield-check" class="size-4 text-warning" /> Pi-hole (fallback)
              </h3>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  Pi-hole URL
                </label>
                <input
                  type="url"
                  name="dns[pihole_url]"
                  value={@pihole_url}
                  placeholder="http://192.168.1.2:8053"
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  API Key
                </label>
                <input
                  type="password"
                  name="dns[pihole_api_key]"
                  placeholder={if(@pihole_api_key_set?, do: "••••••••", else: "Pi-hole API key")}
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
            </div>
          </div>
        </div>

        <div class="pt-2">
          <.button
            type="submit"
            label="Save DNS Settings"
            class="px-5 py-2.5 rounded-lg bg-primary text-primary-content text-sm font-semibold shadow-md shadow-primary/25 hover:shadow-lg hover:shadow-primary/30 transition-all cursor-pointer"
          />
        </div>
      </.form>
    </div>
    """
  end

  defp render_registry(assigns) do
    ~H"""
    <div class="p-4">
      <div class="flex items-center justify-between mb-4">
        <div>
          <h2 class="text-lg font-semibold text-base-content">Self-hosted registry</h2>
          <p class="text-sm text-base-content/50">
            Push images your Swarm nodes pull locally, plus a Docker Hub pull-through cache.
          </p>
        </div>
        <span class={[
          "text-xs font-semibold rounded-full px-3 py-1",
          if(@registry_enabled?,
            do: "bg-success/15 text-success",
            else: "bg-base-content/10 text-base-content/50"
          )
        ]}>
          {if(@registry_enabled?, do: "Running", else: "Disabled")}
        </span>
      </div>

      <div class="space-y-4">
        <div class="rounded-lg border border-warning/20 bg-warning/5 p-4 text-xs text-base-content/70 space-y-1">
          <p>
            Requires a wildcard <code>*.{Homelab.Config.base_domain()}</code>
            TLS cert, which needs a DNS-01 credential — see
            <.link navigate={~p"/settings?section=dns"} class="link link-hover text-primary">
              DNS &amp; Domains
            </.link>
            for the one in effect.
          </p>
          <p>The pull-through mirror caches <strong>docker.io only</strong> — not GHCR/ECR/quay.</p>
        </div>

        <div class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">Credentials & options</h3>
          <.form
            for={%{}}
            id="self-hosted-registry-form"
            phx-submit="save_self_hosted_registry"
            class="space-y-4"
          >
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Username</label>
              <input
                type="text"
                name="registry[username]"
                value={@registry_username}
                placeholder="registry user"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Password</label>
              <input
                type="password"
                name="registry[password]"
                placeholder={if(@registry_password_set?, do: "••••••••", else: "set a password")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Host IP (optional — for auto DNS records)
              </label>
              <input
                type="text"
                name="registry[host_ip]"
                value={@registry_host_ip}
                placeholder="203.0.113.10"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <label class="flex items-center gap-2 text-sm text-base-content/70">
              <input
                type="checkbox"
                name="registry[mirror_enabled]"
                value="true"
                checked={@registry_mirror_enabled?}
                class="rounded"
              /> Also run the docker.io pull-through mirror
            </label>
            <.button
              type="submit"
              label="Save"
              class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
            />
          </.form>
        </div>

        <div class="rounded-lg border border-base-content/[0.06] p-4 flex items-center gap-3">
          <button
            :if={!@registry_enabled?}
            type="button"
            phx-click="enable_registry"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
          >
            Enable & provision
          </button>
          <button
            :if={@registry_enabled?}
            type="button"
            phx-click="disable_registry"
            class="px-4 py-2 rounded-lg bg-error/90 text-error-content text-sm font-medium cursor-pointer"
          >
            Disable
          </button>
        </div>

        <div class="rounded-lg border border-base-content/[0.06] p-4 text-xs space-y-3">
          <h3 class="text-sm font-semibold text-base-content">Node operator instructions</h3>
          <div>
            <p class="text-base-content/50 mb-1">Log in and push from any machine:</p>
            <pre class="bg-base-300 rounded p-2 overflow-x-auto">{"docker login #{@registry_host}\ndocker tag myimage #{@registry_host}/myimage:latest\ndocker push #{@registry_host}/myimage:latest"}</pre>
          </div>
          <div>
            <p class="text-base-content/50 mb-1">
              To use the mirror, add to each node's <code>/etc/docker/daemon.json</code>
              (then <code>systemctl restart docker</code>) — this step is manual per node:
            </p>
            <pre class="bg-base-300 rounded p-2 overflow-x-auto">{"{ \"registry-mirrors\": [\"https://#{@registry_mirror_host}\"] }"}</pre>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp render_registries(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">Registries</h2>
      <div class="space-y-4">
        <%!-- GHCR --%>
        <div class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">GitHub Container Registry</h3>
          <.form
            for={%{"registry" => "ghcr", "ghcr_token" => ""}}
            id="registry-ghcr-form"
            phx-submit="save_registry"
            class="space-y-4"
          >
            <input type="hidden" name="registry[registry]" value="ghcr" />
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                GitHub username
              </label>
              <input
                type="text"
                name="registry[ghcr_username]"
                value={@ghcr_username}
                placeholder="austinkregel"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">GitHub PAT</label>
              <input
                type="password"
                name="registry[ghcr_token]"
                placeholder={if(@ghcr_token_set?, do: "••••••••", else: "Enter token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div class="flex gap-3">
              <.button
                type="submit"
                label="Save"
                class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
              />
              <button
                type="button"
                class="px-4 py-2 rounded-lg text-sm font-medium text-base-content/60 hover:bg-base-content/5 cursor-pointer"
              >
                Test
              </button>
            </div>
          </.form>
        </div>

        <%!-- ECR --%>
        <div class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">AWS ECR</h3>
          <.form
            for={%{"registry" => "ecr"}}
            id="registry-ecr-form"
            phx-submit="save_registry"
            class="space-y-4"
          >
            <input type="hidden" name="registry[registry]" value="ecr" />
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Access Key</label>
              <input
                type="text"
                name="registry[ecr_access_key]"
                placeholder={if(@ecr_configured?, do: "••••••••", else: "AWS Access Key")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Secret Key</label>
              <input
                type="password"
                name="registry[ecr_secret_key]"
                placeholder="AWS Secret Key"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Region</label>
              <input
                type="text"
                name="registry[ecr_region]"
                placeholder="us-east-1"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div class="flex gap-3">
              <.button
                type="submit"
                label="Save"
                class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
              />
              <button
                type="button"
                class="px-4 py-2 rounded-lg text-sm font-medium text-base-content/60 hover:bg-base-content/5 cursor-pointer"
              >
                Test
              </button>
            </div>
          </.form>
        </div>

        <%!-- Docker Hub --%>
        <div class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">Docker Hub</h3>
          <.form
            for={%{"registry" => "docker_hub"}}
            id="registry-dockerhub-form"
            phx-submit="save_registry"
            class="space-y-4"
          >
            <input type="hidden" name="registry[registry]" value="docker_hub" />
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Token</label>
              <input
                type="password"
                name="registry[docker_hub_token]"
                placeholder={if(@docker_hub_token_set?, do: "••••••••", else: "Docker Hub token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div class="flex gap-3">
              <.button
                type="submit"
                label="Save"
                class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
              />
              <button
                type="button"
                class="px-4 py-2 rounded-lg text-sm font-medium text-base-content/60 hover:bg-base-content/5 cursor-pointer"
              >
                Test
              </button>
            </div>
          </.form>
        </div>
      </div>
    </div>
    """
  end

  defp render_import(assigns) do
    ~H"""
    <div class="p-4 space-y-4">
      <%!-- Deployments whose workload still belongs to Swarm after the orchestrator was
            switched. Shown here rather than on each deployment page because the operator
            arrives looking for "why does the UI say my running container is missing", and
            this is the answer to all of them at once. --%>
      <div
        :if={@stranded != []}
        class="rounded-lg border border-warning/30 bg-warning/5 p-4 space-y-3"
      >
        <div>
          <h2 class="text-sm font-semibold text-base-content flex items-center gap-2">
            <.icon name="hero-exclamation-triangle" class="size-4 text-warning" />
            {length(@stranded)} deployment(s) still running under Docker Swarm
          </h2>
          <p class="text-xs text-base-content/60 mt-1 leading-relaxed">
            These were deployed as Swarm services, so their containers are running but the
            platform cannot see them — it looks up a container by what is actually a service
            id, which is why they read as <span class="font-mono">Container not found</span>.
            Reclaiming removes the Swarm service and recreates the workload under the active
            orchestrator. The volumes are untouched, so the data carries over; the service is
            briefly down while it is recreated.
          </p>
        </div>

        <div
          :for={entry <- @stranded}
          class="flex items-center justify-between gap-3 rounded-md bg-base-100 p-2.5"
        >
          <div class="min-w-0">
            <p class="text-sm text-base-content truncate">
              {entry.deployment.app_template.name}
              <span class="text-base-content/40 font-mono text-xs">
                {entry.service_name}
              </span>
            </p>
            <p class="text-[11px] text-base-content/40 font-mono">
              service {String.slice(entry.service_id, 0, 12)} · {length(entry.containers)} task container(s)
            </p>
          </div>
          <button
            type="button"
            phx-click="reclaim_deployment"
            phx-value-id={entry.deployment.id}
            data-confirm={"Remove the Swarm service for #{entry.deployment.app_template.name} and recreate it under the active orchestrator? It will be briefly unavailable."}
            class="px-3 py-1.5 rounded-md bg-warning text-warning-content text-xs font-medium hover:bg-warning/90 transition-colors cursor-pointer whitespace-nowrap"
          >
            Reclaim
          </button>
        </div>
      </div>

      <%!-- Read-only, on purpose. These rows are the residue of imports that never
            finished — including the ones the inert space selector left in the wrong space.
            PRODUCTION.md's policy is that a fix stops the bleeding and never rewrites
            existing rows, because the platform cannot tell damage from a deliberate
            choice. So this lists them and offers no button that changes them. --%>
      <div
        :if={@incomplete_imports != []}
        class="rounded-lg border border-base-content/[0.08] bg-base-200/40 p-4 space-y-3"
      >
        <div>
          <h2 class="text-sm font-semibold text-base-content flex items-center gap-2">
            <.icon name="hero-clock" class="size-4 text-base-content/40" />
            {length(@incomplete_imports)} import(s) that never finished
          </h2>
          <p class="text-xs text-base-content/60 mt-1 leading-relaxed">
            Adopted deployments still <span class="font-mono">pending</span>
            with no container of their own — a previous import planned them and did not
            complete. They are shown here and <strong>nothing is changed automatically</strong>:
            a half-finished import and a deliberate choice look identical from here. Open one
            to retry or remove it.
          </p>
        </div>

        <div
          :for={deployment <- @incomplete_imports}
          class="flex items-center justify-between gap-3 rounded-md bg-base-100 p-2.5"
        >
          <div class="min-w-0">
            <p class="text-sm text-base-content truncate">
              {deployment.app_template.name}
              <span class="text-base-content/40 text-xs">
                in {deployment.tenant.name}
              </span>
            </p>
            <p class="text-[11px] text-base-content/40 font-mono">
              deployment {deployment.id} · {deployment.app_template.slug} · pending, no container
            </p>
          </div>
          <.link
            navigate={~p"/deployments/#{deployment.id}"}
            class="px-3 py-1.5 rounded-md bg-base-content/10 text-xs font-medium hover:bg-base-content/15 transition-colors whitespace-nowrap"
          >
            Open
          </.link>
        </div>
      </div>

      <div class="flex items-start justify-between gap-4">
        <div>
          <h2 class="text-lg font-semibold text-base-content">Import existing stack</h2>
          <p class="text-sm text-base-content/50">
            Discover containers whose folders live under the adoption root below, and migrate
            them into managed, plane-owned volumes. Preview the plan, then Apply — your
            original containers are kept and never deleted.
          </p>
        </div>
        <button
          type="button"
          phx-click="run_discovery"
          class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium hover:bg-primary/90 transition-colors cursor-pointer whitespace-nowrap"
        >
          {if(@import_services, do: "Re-scan", else: "Discover")}
        </button>
      </div>

      <.form
        for={%{}}
        as={:adoption}
        id="adoption-root-form"
        phx-submit="save_adoption_root"
        class="rounded-lg bg-base-200/50 p-3 space-y-2"
      >
        <label class="block text-xs font-medium text-base-content/70">Adoption root</label>
        <div class="flex items-center gap-2">
          <input
            type="text"
            name="adoption[root]"
            value={@adoption_root}
            placeholder="/home/you/.homelab"
            class="flex-1 rounded-lg bg-base-100 border-0 text-sm font-mono text-base-content py-2 px-3"
          />
          <.button
            type="submit"
            label="Save"
            class="px-3 py-2 rounded-lg bg-base-content/10 text-sm font-medium whitespace-nowrap"
          />
        </div>
        <p class="text-[10px] text-base-content/40 leading-snug">
          A container is adoptable when one of its <strong>folder mounts</strong>
          lives under this path. This is a <strong>host</strong>
          path — it is matched against the source Docker reports, not against anything inside this container. The default
          (<code>~/homelab</code>) resolves to <code>/root/homelab</code>
          in here, which no host mount will ever match, so it almost always needs setting.
        </p>
      </.form>

      <%!-- The managed root belongs here, not only under Infrastructure: it is the OTHER
            half of the same decision, set in the same sitting, and an unset one is the
            more dangerous of the two. `PermanentHome` refuses to guess it on a
            containerized install rather than write adopted data to the host's
            /root/homelab-managed — a directory the operator never chose, that no backup
            covers, and that they will not think to look in. --%>
      <.form
        for={%{}}
        as={:managed}
        id="managed-root-form"
        phx-submit="save_managed_root"
        class={[
          "rounded-lg p-3 space-y-2",
          if(@managed_root, do: "bg-base-200/50", else: "bg-error/10 border border-error/25")
        ]}
      >
        <label class="block text-xs font-medium text-base-content/70">Managed root</label>
        <div class="flex items-center gap-2">
          <input
            type="text"
            name="managed[root]"
            value={@managed_root}
            placeholder="/home/you/homelab-managed"
            class="flex-1 rounded-lg bg-base-100 border-0 text-sm font-mono text-base-content py-2 px-3"
          />
          <.button
            type="submit"
            label="Save"
            class="px-3 py-2 rounded-lg bg-base-content/10 text-sm font-medium whitespace-nowrap"
          />
        </div>
        <p :if={@managed_root} class="text-[10px] text-base-content/40 leading-snug">
          The <strong>host</strong>
          disk where copied data physically lives, when you choose "Copy into a managed home".
          Needs headroom, and must be a local disk — a database on a network mount corrupts.
        </p>
        <p :if={is_nil(@managed_root)} class="text-[11px] text-error leading-snug">
          <strong>Not set — imports that copy data are blocked.</strong>
          This instance runs in a container, so there is no safe default:
          <code>~/homelab-managed</code>
          means <code>/root/homelab-managed</code>
          in here, and the daemon would apply that to the <strong>host</strong>. Set an
          absolute host path (or the <code>HOMELAB_MANAGED_ROOT</code>
          env var).
        </p>
      </.form>

      <div
        :if={@import_error}
        class="rounded-lg bg-error/10 border border-error/20 p-3 text-sm text-error"
      >
        {@import_error}
      </div>

      <div
        :if={@import_services == [] && is_nil(@import_error)}
        class="rounded-lg bg-warning/10 border border-warning/20 p-3 text-sm text-base-content/80"
      >
        <p class="font-medium mb-1">Nothing adoptable found.</p>
        <p class="text-xs leading-snug">
          Scanned <strong>{@adoption_total || 0}</strong>
          container(s); none had a folder mount under <code class="font-mono">{@adoption_root}</code>
          . Either the root above is wrong, or the old stack's containers no longer exist —
          adoption reads containers from Docker, not <code>docker-compose.yml</code>
          files, so a stack that has been <code>compose down</code>ed has nothing left to
          discover. Bring it back up first; your folders are untouched.
        </p>
      </div>

      <p
        :if={is_nil(@import_services) && is_nil(@import_error)}
        class="text-sm text-base-content/40 py-6 text-center"
      >
        Click <strong>Discover</strong> to scan the running daemon for in-scope services.
      </p>

      <p :if={@import_services == []} class="text-sm text-base-content/40 py-6 text-center">
        No in-scope services found under the adoption root.
      </p>

      <div :if={@import_services not in [nil, []]} class="space-y-2">
        <div
          :for={svc <- @import_services}
          class="rounded-lg border border-base-content/[0.06] p-3"
        >
          <label class="flex items-start gap-3 cursor-pointer">
            <input
              type="checkbox"
              checked={MapSet.member?(@import_selected, svc.name)}
              phx-click="toggle_import_service"
              phx-value-name={svc.name}
              class="mt-1 rounded"
            />
            <div class="min-w-0 flex-1">
              <div class="flex items-center gap-2 flex-wrap">
                <span class="font-semibold text-sm text-base-content">{svc.name}</span>
                <span class="text-[11px] text-base-content/40 font-mono">{svc.image}</span>
                <span
                  :if={svc.user}
                  class="text-[10px] bg-base-200 rounded px-1.5 py-0.5 text-base-content/60"
                >
                  uid {svc.user}
                </span>
              </div>

              <%!-- A failed import leaves the original container untouched and unlabelled,
                    so discovery offers it again as though nothing had happened — while a
                    :pending deployment and an adopted template already exist from the
                    previous attempt. Say so, with retry framing, instead of presenting it
                    as a new candidate. --%>
              <div
                :if={existing = Map.get(@import_existing, svc.name)}
                class="mt-2 rounded-md border border-warning/30 bg-warning/5 p-2 space-y-1.5"
              >
                <p class="text-[11px] text-base-content/80 leading-snug">
                  <strong>Already imported into {existing.space || "another space"}</strong>
                  — deployment
                  <.link
                    navigate={~p"/deployments/#{existing.deployment_id}"}
                    class="text-primary hover:underline font-mono"
                  >
                    #{existing.deployment_id}
                  </.link>
                  , status <span class="font-mono">{existing.status}</span>{if existing.external_id,
                    do: "",
                    else: ", no container of its own yet"}. Importing again is a
                  <strong>retry</strong>
                  of that same deployment, not a new one — and it can only be retried into
                  the space it is already in.
                </p>

                <div :if={existing.active_release} class="pt-1 border-t border-warning/20">
                  <p class="text-[11px] text-base-content/70 leading-snug">
                    Release <span class="font-mono">#{existing.active_release.id}</span>
                    is still <span class="font-mono">{existing.active_release.status}</span>, so a
                    retry is blocked. If it is stuck, abandon it — that only marks the release
                    finished; it stops nothing and deletes nothing.
                  </p>
                  <button
                    type="button"
                    phx-click="abandon_release"
                    phx-value-id={existing.active_release.id}
                    data-confirm={abandon_confirm(svc.name, existing)}
                    class="mt-1.5 px-2.5 py-1 rounded-md bg-warning/20 text-warning text-[11px] font-medium hover:bg-warning/30 transition-colors cursor-pointer"
                  >
                    Abandon release #{existing.active_release.id}
                  </button>
                </div>
              </div>
              <div class="flex items-center gap-1.5 mt-1.5 flex-wrap">
                <span
                  :if={svc.preserve != []}
                  class="text-[11px] font-semibold text-success bg-success/15 rounded px-2 py-0.5"
                >
                  {length(svc.preserve)} preserve
                </span>
                <span
                  :if={svc.rebuildable != []}
                  class="text-[11px] font-semibold text-info bg-info/15 rounded px-2 py-0.5"
                >
                  {length(svc.rebuildable)} rebuildable
                </span>
                <span
                  :if={Map.get(svc, :external, []) != []}
                  class="text-[11px] font-semibold text-warning bg-warning/15 rounded px-2 py-0.5"
                >
                  {length(Map.get(svc, :external, []))} mounted as-is
                </span>
                <span
                  :if={svc.out_of_scope != []}
                  class="text-[11px] font-semibold text-base-content/50 bg-base-content/10 rounded px-2 py-0.5"
                >
                  {length(svc.out_of_scope)} out of scope
                </span>
              </div>
              <ul :if={svc.preserve != []} class="mt-1.5 space-y-0.5">
                <li :for={m <- svc.preserve} class="text-[11px] text-base-content/45 font-mono">
                  {m.target} ← {m.source}
                </li>
              </ul>
              <%!-- Listed, not just counted. These are the mounts the import will NOT
              back up or copy, and the operator is the only one who can tell whether that
              is right — a NAS share should be passed through, a data dir that merely sits
              outside the adoption root probably means the root is set wrong. --%>
              <ul :if={Map.get(svc, :external, []) != []} class="mt-1.5 space-y-0.5">
                <li
                  :for={m <- Map.get(svc, :external, [])}
                  class="text-[11px] text-warning/70 font-mono"
                >
                  {m.target} ← {m.source} <span class="not-italic">· mounted as-is, not copied</span>
                </li>
              </ul>
            </div>
          </label>
        </div>

        <div class="mt-4 space-y-2">
          <p class="text-xs font-semibold text-base-content/70">Where should the data live?</p>

          <label class={[
            "flex gap-3 rounded-lg border p-3 cursor-pointer transition-colors",
            if(@import_strategy == :migrate,
              do: "border-primary bg-primary/5",
              else: "border-base-content/[0.06] hover:bg-base-content/[0.02]"
            )
          ]}>
            <input
              type="radio"
              name="import_strategy"
              value="migrate"
              checked={@import_strategy == :migrate}
              phx-click="select_import_strategy"
              phx-value-strategy="migrate"
              class="mt-0.5"
            />
            <div>
              <p class="text-sm font-medium text-base-content">Copy into a managed home</p>
              <p class="text-[11px] text-base-content/50 leading-snug">
                Copies each folder into storage this system owns, then cuts over onto the
                copy. Your original folders are never written to, so a failed import rolls
                back to bytes that were never touched. Needs enough free disk for a second
                copy, and takes as long as the copy takes.
              </p>
            </div>
          </label>

          <label class={[
            "flex gap-3 rounded-lg border p-3 cursor-pointer transition-colors",
            if(@import_strategy == :in_place,
              do: "border-primary bg-primary/5",
              else: "border-base-content/[0.06] hover:bg-base-content/[0.02]"
            )
          ]}>
            <input
              type="radio"
              name="import_strategy"
              value="in_place"
              checked={@import_strategy == :in_place}
              phx-click="select_import_strategy"
              phx-value-strategy="in_place"
              class="mt-0.5"
            />
            <div>
              <p class="text-sm font-medium text-base-content">
                Keep the folders where they are
              </p>
              <p class="text-[11px] text-base-content/50 leading-snug">
                Mounts your existing folders straight into the managed container. Nothing is
                copied, so it is near-instant and needs no extra disk — and the folders stay
                exactly where your compose files put them.
                <strong class="text-base-content/70">
                  There is no second copy to fall back on:
                </strong>
                the new container writes to the same directories, so a verified backup is
                the only thing standing between a bad import and your data.
              </p>
            </div>
          </label>
        </div>

        <button
          type="button"
          phx-click="preview_plan"
          disabled={MapSet.size(@import_selected) == 0}
          class="mt-3 px-4 py-2 rounded-lg bg-base-200 text-base-content text-sm font-medium hover:bg-base-300 transition-colors cursor-pointer disabled:opacity-50"
        >
          Preview migration plan
        </button>
      </div>

      <div :if={@import_plan} class="rounded-lg border border-base-content/[0.06] p-4 space-y-3">
        <h3 class="text-sm font-semibold text-base-content">
          Plan preview — {length(@import_plan.services)} service(s), not executed
        </h3>
        <div>
          <p class="text-xs font-semibold text-base-content/60 mb-1">
            Phase 1 — copy while the stack stays up
          </p>
          <ol class="list-decimal list-inside space-y-0.5">
            <li :for={step <- @import_plan.phase1} class="text-[11px] font-mono text-base-content/60">
              {step.type} {plan_step_detail(step)}
            </li>
          </ol>
        </div>
        <div>
          <p class="text-xs font-semibold text-warning/80 mb-1">
            Phase 2 — cutover (one outage; run only after Phase 1 is verified)
          </p>
          <ol class="list-decimal list-inside space-y-0.5">
            <li :for={step <- @import_plan.phase2} class="text-[11px] font-mono text-base-content/60">
              {step.type} {plan_step_detail(step)}
            </li>
          </ol>
        </div>

        <div class="flex items-end gap-3 pt-2 border-t border-base-content/[0.06]">
          <%!-- The form is load-bearing, not decoration. LiveView serializes a change
                event from the input's OWNING FORM (`serializeForm(inputEl.form, ...)`);
                a bare input with `phx-change` and no ancestor form throws
                "form events require the input to be inside a form" in the browser and
                the event never reaches the server. This select had none, so choosing a
                space did nothing at all and every import silently landed in whichever
                space happened to be first. --%>
          <.form for={%{}} as={:import} id="import-tenant-form" phx-change="select_import_tenant">
            <label class="text-xs text-base-content/60">
              Import into space
              <select
                name="tenant_id"
                id="import-tenant-select"
                class="mt-1 block rounded-lg border border-base-content/15 bg-base-100 px-3 py-1.5 text-sm"
              >
                <option
                  :for={tenant <- @tenants}
                  value={tenant.id}
                  selected={tenant.id == @import_tenant_id}
                >
                  {tenant.name}
                </option>
              </select>
            </label>
          </.form>
          <button
            type="button"
            phx-click="apply_import"
            disabled={is_nil(@import_tenant_id)}
            data-confirm="This briefly stops each selected service and cuts it over to a managed container. Originals are kept and never deleted. Continue?"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:bg-primary/90 disabled:opacity-40 cursor-pointer"
          >
            Apply — run migration
          </button>
        </div>
      </div>

      <div :if={@import_result} class="rounded-lg border border-success/20 bg-success/5 p-4 space-y-1">
        <h3 class="text-sm font-semibold text-base-content mb-1">Import started</h3>
        <p :for={r <- @import_result} class="text-xs">
          <.link
            navigate={~p"/deployments/#{r.deployment_id}"}
            class="text-primary hover:underline font-mono"
          >
            {r.service}
          </.link>
          <span class="text-base-content/50">— follow progress on its Releases tab</span>
        </p>
      </div>
    </div>
    """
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

  # The confirmation is part of the fix, not decoration: it names what will and will not be
  # touched, because the operation's whole value is that it is the exit which destroys
  # nothing, and an operator has no other way to know that.
  defp abandon_confirm(service, existing) do
    "Abandon release ##{existing.active_release.id} for #{service}?\n\n" <>
      "WILL happen: the release is marked finished (failed) and stops blocking a retry " <>
      "of deployment ##{existing.deployment_id}.\n\n" <>
      "Will NOT happen: no container is stopped, started or removed; no volume, " <>
      "directory or file is deleted; no secret is revoked. Nothing this release already " <>
      "did is undone — a half-created container or a copied folder stays exactly where it " <>
      "is, and you should check the service by hand before retrying."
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

  # A short human summary of a plan step's resource_handle for the preview.
  defp plan_step_detail(%{resource_handle: %{"container" => c}}), do: "· #{c}"

  defp plan_step_detail(%{resource_handle: %{"targets" => t}}) when is_list(t),
    do: "· #{length(t)} target(s)"

  defp plan_step_detail(%{resource_handle: %{"service" => s}}), do: "· #{s}"
  defp plan_step_detail(_), do: ""

  defp render_users(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">Users</h2>
      <div :if={@users == []} class="py-8 text-center text-sm text-base-content/50">
        No users yet. Users are created when they sign in via OIDC.
      </div>
      <div :if={@users != []}>
        <table class="w-full">
          <thead>
            <tr class="border-b border-base-content/[0.06]">
              <th class="text-left text-[11px] font-semibold uppercase tracking-wider text-base-content/35 px-4 py-3">
                Email
              </th>
              <th class="text-left text-[11px] font-semibold uppercase tracking-wider text-base-content/35 px-4 py-3">
                Name
              </th>
              <th class="text-left text-[11px] font-semibold uppercase tracking-wider text-base-content/35 px-4 py-3">
                Role
              </th>
              <th class="text-left text-[11px] font-semibold uppercase tracking-wider text-base-content/35 px-4 py-3">
                Last Login
              </th>
            </tr>
          </thead>
          <tbody class="divide-y divide-base-content/[0.04]">
            <tr
              :for={user <- @users}
              class={["hover:bg-base-content/[0.02]", Accounts.service?(user) && "opacity-55"]}
            >
              <td class="px-4 py-3 text-sm text-base-content">
                <div class="flex items-center gap-2">
                  <span>{user.email}</span>
                  <span
                    :if={Accounts.service?(user)}
                    class="rounded px-1.5 py-0.5 text-[10px] font-medium uppercase tracking-wide bg-base-content/[0.06] text-base-content/50"
                  >
                    Service
                  </span>
                </div>
              </td>
              <td class="px-4 py-3 text-sm text-base-content/70">{user.name || "—"}</td>
              <td class="px-4 py-3">
                <%!-- `disabled` is an affordance; `Accounts.update_user/2` is the defence. --%>
                <form phx-change="update_user_role" class="inline">
                  <input type="hidden" name="user_id" value={user.id} />
                  <select
                    name="role"
                    disabled={Accounts.service?(user)}
                    title={
                      Accounts.service?(user) &&
                        "Granted by the issuer; change the client's scopes there"
                    }
                    class={[
                      "rounded-lg bg-base-200 border-0 text-sm py-1.5 px-2",
                      if(Accounts.service?(user),
                        do: "text-base-content/40 cursor-not-allowed",
                        else: "text-base-content cursor-pointer"
                      )
                    ]}
                  >
                    <option :if={Accounts.service?(user)} value="service" selected>Service</option>
                    <option
                      :if={not Accounts.service?(user)}
                      value="admin"
                      selected={user.role == :admin}
                    >
                      Admin
                    </option>
                    <option
                      :if={not Accounts.service?(user)}
                      value="member"
                      selected={user.role == :member}
                    >
                      Member
                    </option>
                  </select>
                </form>
              </td>
              <td class="px-4 py-3 text-sm text-base-content/50">
                {(user.last_login_at && Calendar.strftime(user.last_login_at, "%b %d, %Y %H:%M")) ||
                  "—"}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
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

  defp render_catalog(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-1">Catalog</h2>
      <p class="text-xs text-base-content/60 mb-4">
        Choose which catalog sources appear in the Workbench. Nothing is forced on you —
        enable only what you want. It's your server.
      </p>
      <div class="space-y-3">
        <label
          :for={catalog <- @all_catalogs}
          class="flex items-start gap-3 rounded-lg border border-base-content/[0.08] p-3 cursor-pointer"
        >
          <input
            type="checkbox"
            checked={catalog.id in @enabled_catalogs}
            phx-click="toggle_catalog"
            phx-value-id={catalog.id}
            class="mt-1"
          />
          <span class="text-xs">
            <span class="font-semibold text-base-content">{catalog.name}</span>
            <span class="block text-base-content/60">{catalog.description}</span>
          </span>
        </label>
      </div>
    </div>
    """
  end

  defp sweep_mode_label("sever_only"), do: "sever only"
  defp sweep_mode_label("armed"), do: "armed"
  defp sweep_mode_label("paused"), do: "paused"
  defp sweep_mode_label(other), do: other

  defp render_danger_zone(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-error mb-4">Danger Zone</h2>
      <div class="space-y-4">
        <div :if={@tls_enforced?} class="rounded-lg border border-error/20 bg-error/5 p-4">
          <h3 class="text-sm font-semibold text-base-content mb-2">HTTPS enforcement</h3>
          <p class="text-xs text-base-content/60 mb-2">
            A valid certificate was seen for <code>{Homelab.Config.base_domain()}</code>, so the proxy redirects all HTTP
            traffic to HTTPS. Nothing turns this off on its own — a certificate that later
            breaks raises an alert rather than quietly serving this page over plain HTTP.
          </p>
          <p class="text-xs text-base-content/60 mb-4">
            Turning it off puts the box back on plain HTTP until a valid certificate is
            observed again. Do this only to recover from a certificate you cannot fix any
            other way; anyone on your network can read traffic to this page while it is off.
          </p>
          <button
            type="button"
            id="disable-tls-enforcement"
            phx-click="disable_tls_enforcement"
            data-confirm={
              "Serve #{Homelab.Config.base_domain()} over plain HTTP until a valid " <>
                "certificate is seen again?"
            }
            class="px-3 py-2 rounded-lg bg-error/10 text-error text-xs font-semibold hover:bg-error/20 transition-colors cursor-pointer"
          >
            Stop enforcing HTTPS
          </button>
        </div>

        <div class="rounded-lg border border-error/20 bg-error/5 p-4">
          <h3 class="text-sm font-semibold text-base-content mb-2">Orphan sweep</h3>
          <p class="text-xs text-base-content/60 mb-4">
            An orphan is a managed container with no deployment record. Choose what the
            reconciler does when it finds one.
          </p>
          <div class="space-y-3">
            <label class="flex items-start gap-3 cursor-pointer">
              <input
                type="radio"
                name="sweep_mode"
                value="sever_only"
                checked={@sweep_mode == "sever_only"}
                phx-click="save_sweep_mode"
                phx-value-mode="sever_only"
                class="mt-1"
              />
              <span class="text-xs">
                <span class="font-semibold text-base-content">Sever only (default)</span>
                <span class="block text-base-content/60">
                  Orphans lose their public route and are listed below, but are never deleted automatically.
                </span>
              </span>
            </label>
            <label class="flex items-start gap-3 cursor-pointer">
              <input
                type="radio"
                name="sweep_mode"
                value="armed"
                checked={@sweep_mode == "armed"}
                phx-click="save_sweep_mode"
                phx-value-mode="armed"
                data-confirm="Arm the orphan sweep? Managed containers without a deployment record will be PERMANENTLY REMOVED after the grace period."
                class="mt-1"
              />
              <span class="text-xs">
                <span class="font-semibold text-error">Armed</span>
                <span class="block text-base-content/60">
                  Orphans are deleted after the grace period. Use only when you trust every managed label.
                </span>
              </span>
            </label>
            <label class="flex items-start gap-3 cursor-pointer">
              <input
                type="radio"
                name="sweep_mode"
                value="paused"
                checked={@sweep_mode == "paused"}
                phx-click="save_sweep_mode"
                phx-value-mode="paused"
                class="mt-1"
              />
              <span class="text-xs">
                <span class="font-semibold text-base-content">Paused</span>
                <span class="block text-base-content/60">
                  No orphan handling at all — severed routes are not re-enforced. For manual surgery.
                </span>
              </span>
            </label>
          </div>

          <div :if={@orphans != []} class="mt-4">
            <h4 class="text-xs font-semibold text-base-content mb-2">Orphaned containers</h4>
            <table class="w-full text-xs">
              <thead>
                <tr class="text-left text-base-content/50">
                  <th class="py-1 pr-2">Name</th>
                  <th class="py-1 pr-2">Container</th>
                  <th class="py-1 pr-2">Tenant / App</th>
                  <th class="py-1 pr-2">Detected</th>
                  <th class="py-1"></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={orphan <- @orphans} class="border-t border-base-content/[0.06]">
                  <td class="py-1 pr-2 font-mono">{orphan.name}</td>
                  <td class="py-1 pr-2 font-mono text-base-content/50">
                    {String.slice(orphan.id, 0, 12)}
                  </td>
                  <td class="py-1 pr-2">{orphan.tenant || "—"} / {orphan.app || "—"}</td>
                  <td class="py-1 pr-2 text-base-content/50">
                    {Calendar.strftime(orphan.detected_at, "%Y-%m-%d %H:%M")}
                  </td>
                  <td class="py-1 text-right">
                    <button
                      type="button"
                      phx-click="remove_orphan"
                      phx-value-id={orphan.id}
                      data-confirm={"Permanently remove container #{orphan.name}? This cannot be undone."}
                      class="text-error hover:underline cursor-pointer"
                    >
                      Remove now
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
        <div class="rounded-lg border border-error/20 bg-error/5 p-4">
          <h3 class="text-sm font-semibold text-base-content mb-2">Re-run Setup Wizard</h3>
          <p class="text-xs text-base-content/60 mb-4">
            Clears setup completion and returns to the setup wizard. While setup is
            incomplete this instance <strong>does not require anyone to log in</strong> —
            every page is served to every visitor until the wizard is finished again. Only
            an admin can do this, and only while a working OIDC provider is configured to
            finish the wizard with.
          </p>
          <button
            type="button"
            id="rerun-setup-button"
            phx-click="rerun_setup"
            data-confirm="Re-running setup turns authentication OFF for this whole instance until the wizard is finished again — anyone who can reach it will be let straight in. Continue?"
            class="inline-flex items-center gap-2 px-4 py-2 rounded-lg text-sm font-medium text-error hover:bg-error/10 transition-colors cursor-pointer"
          >
            <.icon name="hero-arrow-right" class="size-4" /> Go to Setup
          </button>
        </div>
        <div class="rounded-lg border border-base-content/[0.08] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-2">Export Config</h3>
          <p class="text-xs text-base-content/60 mb-4">
            Download this instance's non-secret settings as JSON. Encrypted secrets are excluded.
          </p>
          <a
            href={~p"/settings/export"}
            download
            class="inline-flex items-center gap-2 px-4 py-2 rounded-lg text-sm font-medium text-base-content/70 hover:bg-base-content/5 cursor-pointer"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" /> Export
          </a>
        </div>
      </div>
    </div>
    """
  end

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
  defp stale_publish_address?(assigns) do
    not Enum.any?(assigns.host_addresses, &(&1.address == assigns.dns_publish_address))
  end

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

  defp acme_source_label(:env), do: "Using the TRAEFIK_DNS_API_TOKEN environment variable"
  defp acme_source_label(:acme_setting), do: "Using the ACME DNS API token below"
  defp acme_source_label(:cloudflare_setting), do: "Using the Cloudflare API token above"
  defp acme_source_label(nil), do: "No DNS-01 credential — TLS is not being issued"

  defp acme_source_detail(:env),
    do: "An environment variable set at boot takes precedence over anything stored here."

  defp acme_source_detail(:acme_setting),
    do: "Set explicitly for ACME, so the Cloudflare token above is left for DNS records."

  defp acme_source_detail(:cloudflare_setting),
    do:
      "The same token used for DNS records. Let's Encrypt needs Zone:Read and " <>
        "Zone:DNS:Edit — if it is missing either, set a dedicated token below."

  defp acme_source_detail(nil),
    do:
      "Add a Cloudflare API token above, or a dedicated one below. The proxy retries " <>
        "every 5 minutes, so no restart is needed."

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
