defmodule HomelabWeb.DeployWizardLive do
  use HomelabWeb, :live_view

  alias Homelab.Auth.OidcDiscovery
  alias Homelab.Catalog
  alias Homelab.Deployments.Access
  alias Homelab.Deployments.Environment
  alias Homelab.Deployments.RuntimeSpec
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Deployments.VolumeSpec
  alias Homelab.Catalog.CatalogEntry
  alias Homelab.Catalog.Dedup
  alias Homelab.Catalog.Lookup
  alias Homelab.Catalog.MetadataEnricher
  alias Homelab.Catalog.Enrichers.ComposeParser
  alias Homelab.Catalog.Enrichers.DatabaseDetector
  alias Homelab.Catalog.Enrichers.InfraDetector
  alias Homelab.Catalog.Enrichers.PortRoles
  alias Homelab.Networking.Hostname
  alias Homelab.SignInProvider
  alias Homelab.Storage
  alias Homelab.Tenants
  alias HomelabWeb.OneLineInput
  alias HomelabWeb.SecretReveal
  alias HomelabWeb.Topology

  require Logger

  @steps ~w(type app network config review)

  # Stands in for a managed volume's name where the wizard cannot know it yet — see
  # `managed_volume_name/4`.
  @unnamed_managed_volume "named after this app and mount path"

  @impl true
  def mount(_params, _session, socket) do
    tenants = Tenants.list_active_tenants()
    registries = Homelab.Config.registries()
    catalogs = Homelab.Config.application_catalogs()

    socket =
      socket
      |> assign(:page_title, "New Deployment")
      |> assign(:step, "type")
      |> assign(:deploy_type, nil)
      |> assign(:tenants, tenants)
      |> assign(:registries, registries)
      |> assign(:catalogs, catalogs)
      |> assign(:search_query, "")
      |> assign(:search_results, [])
      |> assign(:search_loading, false)
      # The registries that answered the last search with an error, and the exit reason
      # when the search itself died. The companion search keeps its own pair.
      |> assign(:search_failures, [])
      |> assign(:search_failed, nil)
      |> assign(:curated_entries, [])
      # :idle until "Load catalog", :loading until every source has answered, then
      # :loaded; `{:failed, reason}` when the load itself died. A source that answered
      # with an error is in `curated_failures`.
      |> assign(:curated_status, :idle)
      |> assign(:curated_failures, [])
      |> assign(:selected_entry, nil)
      |> assign(:selected_template, nil)
      # Set when the operator names an image that an already-existing template does not
      # run. Becomes the new deployment's image_override rather than a rewrite of the
      # shared template — see select_custom/3.
      |> assign(:image_override, nil)
      # Advanced settings, held in assigns rather than form params: the review step has
      # two layouts (form and visual), and threading hidden inputs through both is how
      # they drift apart. These were editable only AFTER deploying, so a GPU or
      # multi-port app always came up wrong once and needed an immediate recreate.
      |> assign(:adv_memory_mb, "")
      |> assign(:adv_cpu_shares, "")
      |> assign(:adv_routed_port, "")
      |> assign(:adv_sticky, false)
      |> assign(:adv_backend_scheme, "http")
      |> assign(:adv_restart_policy, Access.default_restart_policy())
      # Kernel privileges, at CREATE time. An app that needs NET_ADMIN or a device to
      # function at all cannot be deployed first and fixed afterwards — it fails its
      # healthcheck, the release rolls back, and the Runtime card that would have fixed
      # it never becomes reachable.
      |> assign(:adv_capabilities_add, "")
      |> assign(:adv_devices, "")
      |> assign(:adv_sysctls, "")
      # Whose network stack this container will use. Offered at CREATE rather than only
      # afterwards, because an app meant to live behind a VPN must not come up outside
      # it even once — the first boot is the leak.
      |> assign(:network_parent_id, nil)
      |> assign(:netns_candidates, [])
      |> assign(:enriching, nil)
      |> assign(:custom_image, "")
      |> assign(:custom_name, "")
      |> assign(:compose_yaml, "")
      |> assign(:compose_project_dir, "")
      |> assign(:compose_services, [])
      |> assign(:compose_error, nil)
      |> assign(:ports, [])
      |> assign(:volumes, [])
      # Suggestions for the volume rows' name field, read when the config step is first
      # reached — see `maybe_load_known_volumes/2`.
      |> assign(:known_volumes, [])
      # Why that list could not be read, when it could not. A deploy is refused while set.
      |> assign(:known_volumes_error, nil)
      # Extra hostnames beyond the primary domain, as editable rows. A template can seed
      # these (Synapse's /.well-known/matrix apex row); any operator can add their own.
      |> assign(:additional_domains, [])
      |> assign(:env_vars, [])
      |> assign(:revealed_env, MapSet.new())
      |> assign(:db_suggestions, [])
      |> assign(:infra_suggestions, [])
      |> assign(:view_mode, :form)
      |> assign(:companion_query, "")
      |> assign(:companion_results, [])
      |> assign(:companion_loading, false)
      |> assign(:companion_failures, [])
      |> assign(:companion_failed, nil)
      |> put_domain("")
      |> assign(:exposure_mode, "public")
      # Access model: top-level access ("proxy"/"host"/"internal") + proxy auth.
      |> assign(:access, "proxy")
      |> assign(:auth, "public")
      |> assign(:tenant_id, nil)
      |> load_oidc_discovery()

    {:ok, socket}
  end

  # The OIDC suggestion fills authorize-URL variables from the issuer's discovery
  # document, so it is read once per wizard, in a task.
  defp load_oidc_discovery(socket) do
    issuer = Homelab.Settings.get("oidc_issuer") || ""

    if connected?(socket) and issuer != "" do
      socket
      |> assign(:oidc_discovery, :loading)
      |> start_async(:oidc_discovery, fn -> OidcDiscovery.discover(issuer) end)
    else
      assign(socket, :oidc_discovery, nil)
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    step = params["step"] || "type"
    step = if step in @steps, do: step, else: "type"

    already_loaded = socket.assigns.selected_template != nil

    socket =
      socket
      |> assign(:step, step)
      |> maybe_load_from_params(params, already_loaded)
      |> maybe_prefill_from_domain(step)
      |> maybe_load_known_volumes(step)

    {:noreply, socket}
  end

  # The daemon's volume list, read once, when the operator first reaches the step that
  # has a field for it. Not on mount: most of the wizard never shows a volume row, and
  # the first two steps are the ones people abandon. The review step reads it too, since
  # the deploy decides from it which rows borrow another app's volume, and a review
  # reached straight from a link has not been through the config step.
  defp maybe_load_known_volumes(socket, step) when step in ["config", "review"] do
    if connected?(socket) and socket.assigns.known_volumes == [] do
      assign_known_volumes(socket, Storage.volume_names())
    else
      socket
    end
  end

  defp maybe_load_known_volumes(socket, _step), do: socket

  defp assign_known_volumes(socket, {:ok, names}),
    do: assign(socket, known_volumes: names, known_volumes_error: nil)

  defp assign_known_volumes(socket, {:error, reason}),
    do: assign(socket, known_volumes: [], known_volumes_error: reason)

  defp maybe_load_from_params(socket, %{"template_id" => tid}, false = _already_loaded) do
    case Catalog.get_app_template(String.to_integer(tid)) do
      {:ok, template} ->
        env_vars = build_env_var_list(template)

        socket
        |> assign(:deploy_type, "container")
        |> assign(:selected_template, template)
        |> assign_template_exposure(template)
        |> assign(:ports, template.ports || [])
        |> assign(:volumes, template.volumes || [])
        # Seeded from the template's suggestion as EDITABLE rows -- the host is left blank
        # here and filled from the primary domain once the operator types it (see
        # `update_network`), so the operator sees and confirms the row rather than having a
        # guessed apex applied invisibly.
        |> assign(
          :additional_domains,
          editable_suggested_domains(template.suggested_additional_domains)
        )
        |> assign(:env_vars, env_vars)
        |> start_discovery(template_discovery_entry(template))
        |> assign(
          :step,
          if(socket.assigns.step == "type", do: "network", else: socket.assigns.step)
        )
        |> recompute_suggestions()

      {:error, _} ->
        socket
    end
  end

  defp maybe_load_from_params(
         %{assigns: %{deploy_type: nil}} = socket,
         %{"type" => type},
         _already_loaded
       )
       when type in ~w(container compose stack) do
    assign(socket, :deploy_type, type)
  end

  defp maybe_load_from_params(socket, _params, _already_loaded), do: socket

  @app_url_keys ~w(APP_URL BASE_URL SITE_URL APPLICATION_URL NEXTAUTH_URL APP_DOMAIN SERVER_URL)

  defp maybe_prefill_from_domain(socket, "config") do
    domain = socket.assigns[:domain] || ""

    if domain != "" and socket.assigns.selected_template != nil do
      url = "https://#{domain}"

      env_vars =
        Enum.map(socket.assigns.env_vars, fn env ->
          if env["key"] in @app_url_keys and (env["value"] == nil or env["value"] == "") do
            Map.put(env, "value", url)
          else
            env
          end
        end)

      socket
      |> assign(:env_vars, env_vars)
      |> recompute_suggestions()
    else
      recompute_suggestions(socket)
    end
  end

  defp maybe_prefill_from_domain(socket, _step), do: socket

  # Discovery inspects the image in this page's own async task, so it ends when the page
  # does and its outcome always reaches `handle_async/3`: the enriched entry, or the
  # `{:exit, reason}` of a crash. `@enriching` ("Discovering…") is set only here, while
  # that task runs. Picking another app cancels the previous app's discovery.
  defp start_discovery(socket, %CatalogEntry{} = entry) do
    if connected?(socket) do
      pid = self()

      socket
      |> cancel_async(:discovery)
      |> assign(:enriching, "inspecting")
      |> start_async(:discovery, fn -> MetadataEnricher.enrich(entry, progress: pid) end)
    else
      socket
    end
  end

  defp template_discovery_entry(template) do
    %CatalogEntry{
      name: template.name,
      full_ref: template.image,
      project_url: nil,
      source: template.source || "custom",
      default_env: template.default_env || %{},
      required_env: template.required_env || [],
      required_ports:
        Enum.map(template.ports || [], fn p ->
          %{
            "internal" => p["internal"],
            "external" => p["external"],
            "description" => p["description"],
            "role" => p["role"],
            "protocol" => Access.port_protocol(p),
            "optional" => p["optional"]
          }
        end),
      required_volumes:
        Enum.map(template.volumes || [], fn v ->
          %{"path" => v["container_path"], "description" => v["description"]}
        end),
      categories: [template.category],
      stars: 0,
      pulls: 0
    }
  end

  # --- Events: Step navigation ---

  @impl true
  def handle_event("select_type", %{"type" => type}, socket) do
    socket = assign(socket, :deploy_type, type)
    {:noreply, push_patch(socket, to: ~p"/deploy/new?step=app&type=#{type}")}
  end

  def handle_event("go_step", %{"step" => step}, socket) do
    params = build_step_params(socket, step)
    {:noreply, push_patch(socket, to: ~p"/deploy/new?#{params}")}
  end

  def handle_event("back", _params, socket) do
    prev = prev_step(socket.assigns.step)
    params = build_step_params(socket, prev)
    {:noreply, push_patch(socket, to: ~p"/deploy/new?#{params}")}
  end

  # --- Events: App selection ---

  def handle_event("search", %{"query" => query}, socket) do
    if String.trim(query) == "" do
      {:noreply,
       socket
       |> cancel_async(:search)
       |> assign(
         search_results: [],
         search_query: "",
         search_loading: false,
         search_failures: [],
         search_failed: nil
       )}
    else
      send(self(), {:do_search, query})
      {:noreply, assign(socket, search_loading: true, search_query: query)}
    end
  end

  def handle_event("load_curated", _params, socket) do
    send(self(), :load_curated)
    {:noreply, assign(socket, :curated_status, :loading)}
  end

  def handle_event("select_entry", %{"entry" => entry_json}, socket) do
    entry = parse_entry(entry_json)
    template = get_or_create_template_from_entry(entry)
    env_vars = build_env_var_list(template)

    socket =
      socket
      |> assign(:selected_entry, entry)
      |> assign(:selected_template, template)
      |> assign_template_exposure(template)
      |> assign(:ports, template.ports || [])
      |> assign(:volumes, template.volumes || [])
      |> assign(:env_vars, env_vars)
      |> start_discovery(entry)

    params = build_step_params(socket, "network")
    {:noreply, push_patch(socket, to: ~p"/deploy/new?#{params}")}
  end

  def handle_event("select_custom", %{"image" => image, "name" => name}, socket) do
    image = String.trim(image)
    name = String.trim(name)

    if image == "" do
      {:noreply, put_flash(socket, :error, "Image is required")}
    else
      display_name = if name == "", do: image_display_name(image), else: name
      slug = slugify(display_name)

      template_attrs = %{
        slug: slug,
        name: display_name,
        version: "latest",
        image: image,
        description: "Custom deployment",
        source: "custom",
        source_id: image,
        required_env: [],
        default_env: %{},
        volumes: [],
        ports: []
      }

      case custom_template(slug, image, template_attrs) do
        {:ok, {template, image_override}} ->
          entry = %CatalogEntry{
            name: display_name,
            full_ref: image,
            default_env: %{},
            required_env: [],
            required_ports: [],
            required_volumes: [],
            categories: [],
            stars: 0,
            pulls: 0
          }

          socket =
            socket
            |> assign(:selected_template, template)
            |> assign_template_exposure(template)
            |> assign(:image_override, image_override)
            |> assign(:ports, template.ports || [])
            |> assign(:volumes, template.volumes || [])
            |> assign(:env_vars, build_env_var_list(template))
            |> start_discovery(entry)

          params = build_step_params(socket, "network")
          {:noreply, push_patch(socket, to: ~p"/deploy/new?#{params}")}

        {:error, %Ecto.Changeset{} = changeset} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "Couldn't save this image as an app: #{Homelab.ChangesetErrors.to_sentence(changeset)}"
           )}
      end
    end
  end

  def handle_event("advanced_changed", %{"advanced" => advanced}, socket) do
    {:noreply,
     socket
     |> assign(:adv_memory_mb, advanced["memory_mb"] || "")
     |> assign(:adv_cpu_shares, advanced["cpu_shares"] || "")
     |> assign(:adv_routed_port, advanced["routed_port"] || "")
     |> assign(
       :adv_restart_policy,
       advanced["restart_policy"] || Access.default_restart_policy()
     )
     |> assign(:adv_sticky, advanced["sticky"] == "true")
     |> assign(:adv_backend_scheme, advanced["backend_scheme"] || "http")
     |> assign(:adv_capabilities_add, advanced["capabilities_add"] || "")
     |> assign(:adv_devices, advanced["devices"] || "")
     |> assign(:adv_sysctls, advanced["sysctls"] || "")}
  end

  # --- Events: Compose ---

  def handle_event("parse_compose", %{"compose_yaml" => yaml} = params, socket) do
    project_dir = String.trim(params["project_dir"] || "")

    socket =
      socket
      |> assign(:compose_yaml, yaml)
      |> assign(:compose_project_dir, project_dir)

    case ComposeParser.parse_all(yaml, project_dir: project_dir) do
      {:ok, services} when services != [] ->
        env_vars =
          services
          |> Enum.flat_map(fn svc -> svc[:env] || [] end)
          |> Enum.uniq_by(fn %{"key" => k} -> k end)
          |> Enum.map(fn %{"key" => k, "value" => v} ->
            %{"key" => k, "value" => v, "required" => v == "", "secret" => true, "listed" => v}
          end)

        ports =
          services
          |> Enum.flat_map(fn svc -> svc[:ports] || [] end)
          |> Enum.uniq_by(fn p -> p["internal"] end)

        volumes =
          services
          |> Enum.flat_map(fn svc -> svc[:volumes] || [] end)
          |> Enum.uniq_by(fn v -> v["path"] end)

        socket =
          socket
          |> assign(:compose_services, services)
          |> assign(:compose_error, nil)
          |> assign(:ports, ports)
          |> assign(:volumes, volumes)
          |> assign(:env_vars, env_vars)

        params = build_step_params(socket, "config")
        {:noreply, push_patch(socket, to: ~p"/deploy/new?#{params}")}

      {:ok, []} ->
        {:noreply,
         assign(socket, compose_error: "No services found in compose file", compose_services: [])}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           compose_error: "Failed to parse: #{inspect(reason)}",
           compose_services: []
         )}
    end
  end

  # --- Events: Configuration ---

  def handle_event("add_port", _params, socket) do
    ports =
      socket.assigns.ports ++
        [
          %{
            "internal" => "",
            "external" => "",
            "description" => "",
            "optional" => "true",
            "role" => "other",
            "protocol" => "tcp",
            "published" => false
          }
        ]

    {:noreply, assign(socket, :ports, ports)}
  end

  def handle_event("remove_port", %{"index" => idx}, socket) do
    ports = List.delete_at(socket.assigns.ports, String.to_integer(idx))
    {:noreply, assign(socket, :ports, ports)}
  end

  def handle_event("add_volume", _params, socket) do
    volumes =
      socket.assigns.volumes ++
        [%{"container_path" => "", "description" => "", "optional" => "true"}]

    {:noreply, assign(socket, :volumes, volumes)}
  end

  def handle_event("remove_volume", %{"index" => idx}, socket) do
    volumes = List.delete_at(socket.assigns.volumes, String.to_integer(idx))
    {:noreply, assign(socket, :volumes, volumes)}
  end

  def handle_event("add_env_var", _params, socket) do
    new = %{"key" => "", "value" => "", "required" => false, "secret" => true}
    env_vars = socket.assigns.env_vars ++ [new]
    {:noreply, assign(socket, :env_vars, env_vars)}
  end

  def handle_event("remove_env_var", %{"index" => idx}, socket) do
    idx = String.to_integer(idx)
    env_vars = List.delete_at(socket.assigns.env_vars, idx)

    {:noreply,
     socket
     |> assign(:env_vars, env_vars)
     |> assign(:revealed_env, SecretReveal.drop_index(socket.assigns.revealed_env, idx))}
  end

  def handle_event("toggle_env_visibility", %{"secret" => idx}, socket) do
    idx = String.to_integer(idx)

    {:noreply,
     assign(socket, :revealed_env, SecretReveal.toggle(socket.assigns.revealed_env, idx))}
  end

  def handle_event("toggle_env_secret", %{"index" => idx}, socket) do
    env_vars =
      List.update_at(
        socket.assigns.env_vars,
        String.to_integer(idx),
        &Map.put(&1, "secret", not env_secret?(&1))
      )

    {:noreply, assign(socket, :env_vars, env_vars)}
  end

  # --- Events: Database suggestions ---

  def handle_event("wire_db_secrets", %{"db-type" => db_type_str}, socket) do
    db_type = String.to_existing_atom(db_type_str)
    suggestion = Enum.find(socket.assigns.db_suggestions, &(&1.db_type == db_type))

    if suggestion do
      shared_password = DatabaseDetector.generate_secret(24)

      env_vars =
        Enum.map(socket.assigns.env_vars, fn env ->
          case Map.get(suggestion.wiring, env["key"]) do
            nil ->
              env

            value ->
              actual =
                if sensitive_key?(env["key"]),
                  do: shared_password,
                  else: value

              %{env | "value" => actual}
          end
        end)

      {:noreply,
       socket
       |> assign(:env_vars, env_vars)
       |> recompute_suggestions()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("add_companion_db", %{"db-type" => db_type_str}, socket) do
    db_type = String.to_existing_atom(db_type_str)
    suggestion = Enum.find(socket.assigns.db_suggestions, &(&1.db_type == db_type))

    if suggestion do
      shared_password = DatabaseDetector.generate_secret(24)

      companion_env =
        Map.new(suggestion.companion_env, fn {k, v} ->
          if sensitive_key?(k), do: {k, shared_password}, else: {k, v}
        end)

      env_vars =
        Enum.map(socket.assigns.env_vars, fn env ->
          case Map.get(suggestion.wiring, env["key"]) do
            nil ->
              env

            value ->
              actual =
                if sensitive_key?(env["key"]),
                  do: shared_password,
                  else: value

              %{env | "value" => actual}
          end
        end)

      companion_slug = "#{db_type}-companion"
      companion_name = "#{suggestion.label} (companion)"

      companion_env_list =
        Enum.map(companion_env, fn {k, v} ->
          %{"key" => k, "value" => v, "required" => true}
        end)

      companion_service =
        %{
          name: companion_slug,
          image: suggestion.image,
          ports: suggestion.companion_ports,
          volumes: suggestion.companion_volumes,
          env: companion_env_list,
          depends_on: []
        }
        |> keep_infrastructure_internal()

      compose_services = socket.assigns.compose_services ++ [companion_service]

      {:noreply,
       socket
       |> assign(:env_vars, env_vars)
       |> assign(:compose_services, compose_services)
       |> assign(
         :deploy_type,
         if(socket.assigns.deploy_type == "container",
           do: "compose",
           else: socket.assigns.deploy_type
         )
       )
       |> put_flash(
         :info,
         "#{companion_name} will be deployed alongside your app with shared credentials."
       )
       |> recompute_suggestions()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("companion_search", %{"value" => query}, socket) do
    if String.trim(query) == "" do
      {:noreply,
       socket
       |> cancel_async(:companion_search)
       |> assign(
         companion_results: [],
         companion_query: "",
         companion_loading: false,
         companion_failures: [],
         companion_failed: nil
       )}
    else
      send(self(), {:do_companion_search, query})
      {:noreply, assign(socket, companion_loading: true, companion_query: query)}
    end
  end

  def handle_event("add_companion_entry", %{"entry" => entry_json}, socket) do
    entry = parse_entry(entry_json)

    slug =
      entry.name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")

    already_added =
      Enum.any?(socket.assigns.compose_services, fn svc -> svc[:name] == slug end)

    if already_added do
      {:noreply, put_flash(socket, :error, "#{entry.name} is already added.")}
    else
      ports =
        Enum.map(entry.required_ports || [], fn p ->
          %{
            "internal" => p["internal"] || to_string(p[:internal]),
            "external" => p["external"] || to_string(p[:external]),
            "role" => p["role"] || p[:role] || "other",
            "description" => p["description"] || p[:description] || "",
            "published" => false
          }
        end)

      volumes =
        Enum.map(entry.required_volumes || [], fn v ->
          %{
            "container_path" => v["path"] || v[:path] || v["container_path"] || "/data",
            "description" => v["description"] || v[:description] || ""
          }
        end)

      env =
        Enum.map(entry.default_env || %{}, fn {k, v} ->
          secret? = Environment.secret_by_default?(entry.env_schema, k)
          %{"key" => k, "value" => v, "required" => false, "secret" => secret?}
        end)

      companion_service =
        %{
          name: slug,
          image: entry.full_ref,
          ports: ports,
          volumes: volumes,
          env: env,
          depends_on: []
        }
        |> keep_infrastructure_internal()

      compose_services = socket.assigns.compose_services ++ [companion_service]

      {:noreply,
       socket
       |> assign(:compose_services, compose_services)
       |> assign(:companion_query, "")
       |> assign(:companion_results, [])
       |> assign(
         :deploy_type,
         if(socket.assigns.deploy_type == "container",
           do: "compose",
           else: socket.assigns.deploy_type
         )
       )
       |> put_flash(:info, "#{entry.name} added as a companion service.")
       |> recompute_suggestions()}
    end
  end

  def handle_event("add_companion_custom", %{"image" => image}, socket) do
    image = String.trim(image)

    if image == "" do
      {:noreply, socket}
    else
      slug = image |> String.split("/") |> List.last() |> String.split(":") |> hd()

      already_added =
        Enum.any?(socket.assigns.compose_services, fn svc -> svc[:name] == slug end)

      if already_added do
        {:noreply, put_flash(socket, :error, "#{slug} is already added.")}
      else
        companion_service =
          %{
            name: slug,
            image: image,
            ports: [],
            volumes: [],
            env: [],
            depends_on: []
          }
          |> keep_infrastructure_internal()

        compose_services = socket.assigns.compose_services ++ [companion_service]

        {:noreply,
         socket
         |> assign(:compose_services, compose_services)
         |> assign(:companion_query, "")
         |> assign(:companion_results, [])
         |> assign(
           :deploy_type,
           if(socket.assigns.deploy_type == "container",
             do: "compose",
             else: socket.assigns.deploy_type
           )
         )
         |> put_flash(:info, "#{slug} added as a companion service.")
         |> recompute_suggestions()}
      end
    end
  end

  def handle_event("remove_companion_service", %{"name" => name}, socket) do
    compose_services =
      Enum.reject(socket.assigns.compose_services, fn svc -> svc[:name] == name end)

    deploy_type =
      if compose_services == [] and socket.assigns.deploy_type == "compose",
        do: "container",
        else: socket.assigns.deploy_type

    {:noreply,
     socket
     |> assign(:compose_services, compose_services)
     |> assign(:deploy_type, deploy_type)
     |> recompute_suggestions()}
  end

  def handle_event("apply_infra", %{"infra-id" => infra_id_str}, socket) do
    infra_id = String.to_existing_atom(infra_id_str)
    suggestion = Enum.find(socket.assigns.infra_suggestions, &(&1.id == infra_id))

    if suggestion && suggestion.fills != %{} do
      env_vars =
        Enum.map(socket.assigns.env_vars, fn env ->
          case Map.get(suggestion.fills, env["key"]) do
            nil -> env
            value -> %{env | "value" => value}
          end
        end)

      {:noreply,
       socket
       |> assign(:env_vars, env_vars)
       |> recompute_suggestions()
       |> put_flash(:info, "#{suggestion.label} values applied.")}
    else
      {:noreply, socket}
    end
  end

  # Each option names its own mode, so clicking the one already selected keeps it.
  def handle_event("set_view_mode", %{"mode" => mode}, socket) when mode in ~w(form visual) do
    {:noreply, assign(socket, :view_mode, String.to_existing_atom(mode))}
  end

  def handle_event(
        "topology_change",
        %{"node_id" => _node_id, "key" => key, "value" => value},
        socket
      ) do
    socket =
      case key do
        "exposure" -> choose_exposure(socket, value)
        _ -> socket
      end

    {:noreply, socket}
  end

  def handle_event("topology_add", %{"column" => column}, socket) do
    case column do
      "infrastructure" ->
        {:noreply, put_flash(socket, :info, "Use the config step to add companion databases.")}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("topology_remove", %{"node-id" => _node_id}, socket) do
    {:noreply, socket}
  end

  def handle_event("apply_all_infra", _params, socket) do
    all_fills =
      socket.assigns.infra_suggestions
      |> Enum.flat_map(fn s -> Map.to_list(s.fills) end)
      |> Map.new()

    env_vars =
      Enum.map(socket.assigns.env_vars, fn env ->
        case Map.get(all_fills, env["key"]) do
          nil -> env
          value -> %{env | "value" => value}
        end
      end)

    {:noreply,
     socket
     |> assign(:env_vars, env_vars)
     |> recompute_suggestions()
     |> put_flash(:info, "All infrastructure values applied.")}
  end

  # --- Events: Network ---

  def handle_event("update_network", %{"network" => network_params} = _params, socket) do
    domain = network_params["domain"] || socket.assigns.domain

    # Round-trip the domain rows into assigns (the deploy handler reads them from there,
    # not from the review-step form), then fill any still-blank host from the parent of the
    # primary domain -- matrix.example.com -> example.com. A host the operator typed is
    # non-blank and left untouched.
    additional_domains =
      network_params
      |> Map.get("domains")
      |> sync_wizard_domains(socket.assigns.additional_domains)
      |> fill_suggested_hosts(domain)

    socket =
      socket
      # `put_domain/2`, not `assign(:domain, ...)`: it also refreshes `:domain_preview`,
      # which is the operator's only sight of how a multi-host value split. Assigning the
      # raw field alone leaves those chips one edit behind.
      |> put_domain(domain)
      |> assign(:additional_domains, additional_domains)
      |> assign(:tenant_id, non_blank(network_params["tenant_id"]) || socket.assigns.tenant_id)
      # `""` is a real value — the operator choosing "its own network" — so it must not
      # fall through to the previous choice the way a blank domain does.
      |> assign(
        :network_parent_id,
        Map.get(network_params, "network_parent_id", socket.assigns.network_parent_id)
      )
      # The candidate list is per-space, so changing space changes it.
      |> assign_netns_candidates()
      # Host ports and host networking are unreachable from inside another container's
      # namespace. Silently leaving one selected would deploy an access mode the
      # changeset then refuses, with the error pointing at a field two steps back.
      |> reset_access_if_netns()

    {:noreply, socket}
  end

  def handle_event("update_network", params, socket) do
    socket =
      socket
      |> assign_exposure(params["exposure_mode"] || socket.assigns.exposure_mode)

    {:noreply, socket}
  end

  def handle_event("wizard_add_domain", _params, socket) do
    blank = %{"host" => "", "path_prefix" => "", "port" => ""}
    {:noreply, assign(socket, :additional_domains, socket.assigns.additional_domains ++ [blank])}
  end

  def handle_event("wizard_remove_domain", %{"index" => idx}, socket) do
    domains = List.delete_at(socket.assigns.additional_domains, String.to_integer(idx))
    {:noreply, assign(socket, :additional_domains, domains)}
  end

  # Access model: choose the access mode (proxy/host/internal) and, for proxy,
  # the auth level. Both derive the canonical `exposure_mode`.
  def handle_event("update_access", %{"access" => access}, socket) do
    if netns_forbidden_access?(socket.assigns.network_parent_id, access) do
      {:noreply, socket}
    else
      exposure = Access.exposure_for(access, socket.assigns.auth)
      {:noreply, socket |> assign(:access, access) |> assign(:exposure_mode, exposure)}
    end
  end

  def handle_event("update_auth", %{"auth" => auth}, socket),
    do: {:noreply, choose_exposure(socket, Access.exposure_for("proxy", auth))}

  # Keep the config-step assigns in sync as the user edits, so navigation and the
  # Review step reflect the latest ports/volumes/env (no stale-assign bug).
  def handle_event("config_changed", params, socket) do
    {:noreply,
     socket
     |> assign(:ports, sync_ports(params["ports"], socket.assigns.ports))
     |> assign(:volumes, sync_volumes(params["volumes"], socket.assigns.volumes))
     |> assign(:env_vars, sync_env(params["env"], socket.assigns.env_vars))}
  end

  # --- Events: Deploy ---

  # Which rows borrow another app's volume is decided from the daemon's list. Without it
  # the deploy is refused: an empty list would record every shared volume as one this
  # app owns. The list is read again first, so a daemon that has come back is used.
  def handle_event(event, params, %{assigns: %{known_volumes_error: reason}} = socket)
      when event in ["deploy", "deploy_compose"] and not is_nil(reason) do
    case Storage.volume_names() do
      {:ok, names} ->
        handle_event(event, params, assign_known_volumes(socket, {:ok, names}))

      {:error, reason} ->
        {:noreply,
         socket
         |> assign_known_volumes({:error, reason})
         |> put_flash(:error, Storage.volume_names_error(reason))}
    end
  end

  def handle_event("deploy", params, socket) do
    tenant_id = params["tenant_id"] || socket.assigns.tenant_id
    exposure_mode = params["exposure_mode"] || socket.assigns.exposure_mode
    # A domain only applies to reverse-proxy access; host/internal ignore it.
    domain_attrs =
      if Access.access_of(exposure_mode) == "proxy",
        do: domain_attrs(params["domain"] || socket.assigns.domain),
        else: %{domain: nil, additional_domains: []}

    if tenant_id == nil or tenant_id == "" do
      {:noreply, put_flash(socket, :error, "Please select a space.")}
    else
      template = socket.assigns.selected_template

      ports = parse_port_params(params["ports"])
      volumes = parse_volume_params(params["volumes"], socket, template)

      # The ports, volumes and access chosen here belong to THIS deployment, as its
      # overrides. The template is shared by every deployment of the app, and the ones
      # without an override of their own inherit from it, so writing these onto it would
      # change what those deployments run. `blank_to_nil_list` because `Access` inherits
      # only on nil: an empty list would override the template rather than defer to it.
      attrs =
        %{
          tenant_id: String.to_integer(tenant_id),
          env: env_attrs(socket.assigns.env_vars),
          image_override: socket.assigns[:image_override],
          ports_override: blank_to_nil_list(ports),
          volumes_override: blank_to_nil_list(volumes),
          exposure_mode_override: exposure_mode
        }
        |> Map.put(:app_template_id, template.id)
        |> Map.merge(domain_attrs)
        |> Map.merge(advanced_attrs(socket))
        |> merge_wizard_domains(socket, Access.access_of(exposure_mode))
        |> Map.merge(netns_attrs(socket))

      # The saga, not `deploy_now/1`: it re-deploys the netns donor first (re-deriving
      # its kill-switch env from the new child) and records `netns_parent_external_id`.
      attrs
      |> Homelab.Deployments.create_and_deploy_release()
      |> deploy_reply(socket, template)
    end
  end

  def handle_event("deploy_compose", params, socket) do
    tenant_id = params["tenant_id"] || socket.assigns.tenant_id
    domain_attrs = domain_attrs(params["domain"] || socket.assigns.domain)
    exposure_mode = params["exposure_mode"] || socket.assigns.exposure_mode

    if tenant_id == nil or tenant_id == "" do
      {:noreply, put_flash(socket, :error, "Please select a space.")}
    else
      main_template = socket.assigns.selected_template
      ports = parse_port_params(params["ports"])
      volumes = parse_volume_params(params["volumes"], socket, main_template)

      # The config step edits a FLATTENED, deduped view of every service's ports, volumes
      # and env — and this handler used to read each service's RAW parsed values instead,
      # so every edit made on that screen was silently discarded.
      #
      # It bites hardest on folder mounts. Compose writes them relative (`./config:/config`),
      # which cannot be resolved without the project directory, so the config step exists
      # precisely to let the operator supply the real host path — and then the import used
      # the relative one anyway, failed volume validation, dropped the service, and reported
      # "Could not start the deployment". The wizard looked like it did not support folder
      # mounts at all.
      #
      # Edits are keyed back to services by the SAME key the flattening deduped on, which is
      # the only correspondence that exists.
      edits = %{
        volumes: index_by(volumes, "container_path"),
        ports: index_by(ports, "internal"),
        env: socket.assigns.env_vars |> Enum.filter(& &1["listed"]) |> index_by("key")
      }

      main_result =
        if main_template && main_template.id do
          # Overrides on this deployment, never writes to the shared template — see the
          # "deploy" handler.
          Homelab.Deployments.create_deployment(
            %{
              tenant_id: String.to_integer(tenant_id),
              app_template_id: main_template.id,
              env: env_attrs(socket.assigns.env_vars),
              ports_override: blank_to_nil_list(ports),
              volumes_override: blank_to_nil_list(volumes),
              exposure_mode_override: exposure_mode
            }
            |> Map.merge(domain_attrs)
            # The Advanced panel is rendered on the review step for BOTH paths, but only
            # the plain "deploy" handler ever read it — a compose import silently threw
            # away every limit, routed port and restart policy the operator had just
            # filled in, with the panel still showing them on screen.
            |> Map.merge(advanced_attrs(socket))
            |> merge_wizard_domains(socket, Access.access_of(exposure_mode))
          )
        end

      # Which compose service is the APP. `deploy_release/2` needs one: it deploys the
      # companions first and the app last, and only the app's ingress is published.
      #
      # When a template was chosen separately, that is the app and every compose service
      # is a companion. When it was NOT — a plain "paste a compose file" import, which is
      # the common case — nothing used to fill the role: `main_result` stayed nil, so the
      # handler created every deployment ROW and then fell through to "Could not start the
      # deployment", leaving orphaned `:pending` rows and planning no release at all. The
      # import dead-ended at exactly the point it looked like it had worked.
      primary_name =
        if main_result, do: nil, else: compose_primary_name(socket.assigns.compose_services)

      services_by_name =
        Map.new(socket.assigns.compose_services, &{to_string(&1[:name]), &1})

      # Create the compose deployment ROWS. Companions carry no domain — they are internal
      # dependencies, never ingress-published. The release saga deploys them.
      #
      # Donors first, threading their ids through the fold: a child needs its donor's row
      # to point at, and `deploy_release/2` deploys companions in this order.
      {compose_deployments, _created_ids} =
        socket.assigns.compose_services
        |> order_netns_donors_first()
        |> Enum.map_reduce(%{}, fn svc, created ->
          primary? = primary_name != nil and svc[:name] == primary_name
          slug = slugify(svc[:name] || "compose-service")
          image = svc[:image] || ""

          # This service's rows, with whatever the operator changed on the config step
          # applied over them. Without this the screen is decorative on the compose path.
          svc_ports = apply_edits(svc[:ports], edits.ports, "internal")
          svc_volumes = apply_edits(svc[:volumes], edits.volumes, "container_path", "path")
          svc_env = apply_env_edits(svc[:env], edits.env)

          template_attrs = %{
            slug: slug,
            name: svc[:name] || slug,
            version: "latest",
            image: image,
            description: "From compose file",
            source: "compose",
            source_id: image,
            ports: svc_ports,
            # Through VolumeSpec, so a companion's folder mounts keep their host paths.
            # A database companion is exactly where dropping them hurts most.
            volumes: VolumeSpec.parse(svc_volumes),
            # A template is shared and is not encrypted, so it has the names of the
            # variables, and the deployment the values.
            default_env: %{},
            required_env: svc_env |> Enum.map(& &1["key"]) |> Enum.uniq(),
            depends_on: svc[:depends_on] || [],
            exposure_mode: compose_exposure_mode(exposure_mode, svc),
            # What the service is allowed to ask the KERNEL for. Dropping these was the
            # difference between an import that looks complete and a container that
            # cannot do its job — a VPN client with no NET_ADMIN starts, fails to open
            # a tunnel, and reports it as its own error.
            capabilities_add: blank_to_nil_list(svc[:capabilities_add]),
            capabilities_drop: blank_to_nil_list(svc[:capabilities_drop]),
            devices: blank_to_nil_list(svc[:devices]),
            sysctls: svc[:sysctls] || %{},
            # Both already existed on the template and were still never imported.
            command: svc[:command],
            entrypoint: svc[:entrypoint]
          }

          with {:ok, netns_parent_id} <- netns_parent_id(svc, services_by_name, created),
               {:ok, template} <- resolve_compose_template(slug, template_attrs) do
            attrs =
              %{
                tenant_id: String.to_integer(tenant_id),
                app_template_id: template.id,
                env: env_attrs(svc_env),
                # This compose service's shape belongs to THIS deployment, not to a
                # template other deployments inherit from.
                ports_override: blank_to_nil_list(template_attrs.ports),
                volumes_override: blank_to_nil_list(template_attrs.volumes),
                # `restart:` has a home (`restart_policy_override`) but has never been
                # imported, so every compose service arrived on the platform default
                # regardless of what its file said.
                restart_policy_override: svc[:restart],
                # Named here too: a template with this name may exist with another access.
                exposure_mode_override: svc[:exposure_mode],
                network_parent_id: netns_parent_id
              }
              # The Advanced panel describes ONE workload, so it applies to the app and
              # not to its companions — a routed port or memory ceiling copied onto five
              # services is not what the operator asked for. The domain and its aliases
              # ride along for the same reason: companions are internal, and a hostname
              # copied onto five of them is five routers fighting over one name.
              |> then(fn attrs ->
                if primary?,
                  do: attrs |> Map.merge(advanced_attrs(socket)) |> Map.merge(domain_attrs),
                  else: attrs
              end)

            case Homelab.Deployments.create_deployment(attrs) do
              {:ok, deployment} ->
                # Keyed by COMPOSE service name — what a sibling's `network_mode` names.
                {{:ok, {primary?, deployment}},
                 Map.put(created, to_string(svc[:name]), deployment.id)}

              {:error, changeset} ->
                {{:error, {svc[:name] || slug, changeset_message(changeset)}}, created}
            end
          else
            {:error, message} -> {{:error, {svc[:name] || slug, message}}, created}
          end
        end)

      {created, failures} =
        Enum.split_with(compose_deployments, &match?({:ok, _}, &1))

      compose_deployments = Enum.map(created, fn {:ok, entry} -> entry end)
      failures = Enum.map(failures, fn {:error, failure} -> failure end)

      {app_deployment, companion_deployments} =
        resolve_compose_app(main_result, compose_deployments)

      cond do
        # Nothing usable came out. Say WHICH service and WHY — the old flash named
        # neither, which is how "this wizard does not support folder mounts" became the
        # obvious conclusion from "my compose file imported to nothing".
        is_nil(app_deployment) ->
          {:noreply, put_flash(socket, :error, compose_failure_message(failures))}

        failures != [] ->
          {:ok, _release} =
            Homelab.Deployments.deploy_release(app_deployment, companion_deployments)

          {:noreply,
           socket
           |> put_flash(
             :error,
             "Deployed #{length(companion_deployments) + 1} service(s), but skipped " <>
               "#{describe_failures(failures)}"
           )
           |> push_navigate(to: ~p"/")}

        true ->
          {:ok, _release} =
            Homelab.Deployments.deploy_release(app_deployment, companion_deployments)

          {:noreply,
           socket
           |> put_flash(
             :info,
             "Deployment started — provisioning #{length(companion_deployments) + 1} service(s)."
           )
           |> push_navigate(to: ~p"/")}
      end
    end
  end

  defp deploy_reply({:ok, %{deployment: _deployment, release: _release}}, socket, template) do
    {:noreply,
     socket
     |> put_flash(:info, "#{template.name} deployment started!")
     |> push_navigate(to: ~p"/")}
  end

  # `inspect(changeset.errors)` put a keyword list on screen with its `%{count}`
  # placeholders still unresolved. Same messages, rendered as a sentence.
  defp deploy_reply({:error, %Ecto.Changeset{} = changeset}, socket, _template) do
    {:noreply, put_flash(socket, :error, "Deployment failed: #{changeset_message(changeset)}")}
  end

  defp deploy_reply({:error, reason}, socket, _template) do
    {:noreply, put_flash(socket, :error, "Deployment failed: #{deploy_error_message(reason)}")}
  end

  defp compose_failure_message([]), do: "Could not start the deployment."

  defp compose_failure_message(failures),
    do: "Could not start the deployment — #{describe_failures(failures)}"

  defp describe_failures(failures) do
    Enum.map_join(failures, "; ", fn {name, message} -> "#{name}: #{message}" end)
  end

  # Splits the created rows into the one app and its companions.
  #
  # A separately-chosen template is the app and every compose service is a companion.
  # Otherwise the app is the row flagged primary during creation; the fallback to the
  # first row matters when the primary service's template could not be resolved, and is
  # still better than the old behaviour of deploying nothing.
  defp resolve_compose_app({:ok, main_deployment}, compose_deployments) do
    {main_deployment, Enum.map(compose_deployments, fn {_primary?, d} -> d end)}
  end

  defp resolve_compose_app(_main_result, compose_deployments) do
    case Enum.split_with(compose_deployments, fn {primary?, _d} -> primary? end) do
      {[{_primary?, app} | extra], companions} ->
        {app, Enum.map(extra ++ companions, fn {_primary?, d} -> d end)}

      {[], []} ->
        {nil, []}

      {[], rows} ->
        fallback_compose_app(rows)
    end
  end

  # The primary service could not be imported. Prefers a row nothing else lives inside:
  # the app is deployed last, so a namespace donor picked here would come up after the
  # containers that need it.
  defp fallback_compose_app(rows) do
    donor_ids = MapSet.new(rows, fn {_primary?, d} -> d.network_parent_id end)

    {app, companions} =
      case Enum.split_with(rows, fn {_primary?, d} -> not MapSet.member?(donor_ids, d.id) end) do
        {[{_primary?, app} | rest], donors} -> {app, donors ++ rest}
        {[], [{_primary?, app} | rest]} -> {app, rest}
      end

    {app, Enum.map(companions, fn {_primary?, d} -> d end)}
  end

  # The compose service whose network namespace this one runs in, or nil. `container:x`
  # is resolved against the bundle's service names too, and refused when it misses.
  defp netns_target(svc) do
    case svc[:network_mode] do
      {_kind, target} -> to_string(target)
      _mode -> nil
    end
  end

  defp netns_donor_names(services) do
    services
    |> Enum.map(&netns_target/1)
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  # Donors ahead of their children, stable otherwise. One partition is enough: depth is
  # one, so a donor is never itself a child.
  defp order_netns_donors_first(services) do
    donor_names = netns_donor_names(services)

    Enum.sort_by(services, fn svc ->
      if MapSet.member?(donor_names, to_string(svc[:name])), do: 0, else: 1
    end)
  end

  # The service the release is about. Never a namespace donor: the app is deployed last,
  # and a donor deployed after the containers living in its namespace leaves them with
  # nothing to join.
  defp compose_primary_name(services) do
    donor_names = netns_donor_names(services)

    services
    |> Enum.reject(&MapSet.member?(donor_names, to_string(&1[:name])))
    |> ComposeParser.primary_name()
    |> Kernel.||(ComposeParser.primary_name(services))
  end

  # The deployment id this service's `network_mode` points at, or a refusal. A child
  # that cannot be placed in its donor's namespace is skipped rather than created on
  # the space's network, where it would look healthy while running outside the tunnel.
  defp netns_parent_id(svc, services_by_name, created) do
    case netns_target(svc) do
      nil -> {:ok, nil}
      target -> resolve_netns_target(to_string(svc[:name]), target, services_by_name, created)
    end
  end

  defp resolve_netns_target(name, target, services_by_name, created) do
    donor = Map.get(services_by_name, target)

    cond do
      target == name ->
        {:error,
         "its network mode points at itself, so there is no other container's network " <>
           "for it to join"}

      is_nil(donor) ->
        {:error,
         "it runs inside #{target}'s network, and no service called #{target} is in " <>
           "this file. Importing it on the space's network instead would take it outside " <>
           "whatever that container provides — for a service behind a VPN, outside the tunnel"}

      netns_target(donor) != nil ->
        {:error,
         "it runs inside #{target}'s network and #{target} runs inside another " <>
           "container's. Only one level of this is supported: a re-created container in " <>
           "the middle of a chain orphans everything downstream with nothing to say so"}

      true ->
        case Map.fetch(created, target) do
          {:ok, donor_id} ->
            {:ok, donor_id}

          :error ->
            {:error,
             "#{target}, whose network it runs inside, could not be imported — so there " <>
               "is no namespace for it to join"}
        end
    end
  end

  # A database, cache or storage service added beside the app is reached on the space's
  # network. The app's access is not passed on to it: with the app on the host's network,
  # the service would listen on the host's ports too, which nobody asked for.
  defp keep_infrastructure_internal(service) do
    infrastructure? =
      Topology.classify_image(service.image) in [:database, :cache, :storage] or
        Enum.any?(service.ports, &(&1["role"] == "database"))

    if infrastructure?, do: Map.put(service, :exposure_mode, "service"), else: service
  end

  defp compose_exposure_mode(_app_mode, %{exposure_mode: mode}),
    do: String.to_existing_atom(mode)

  # A child has no ports of its own to bind, so `Netns` refuses both host modes. The
  # proxy modes stand: its Traefik labels are emitted onto the donor.
  defp compose_exposure_mode(exposure_mode, svc) do
    mode = String.to_existing_atom(exposure_mode)

    cond do
      is_nil(netns_target(svc)) -> mode
      mode in [:host, :host_network] -> :service
      true -> mode
    end
  end

  # --- Info handlers ---

  # Catalog sources and registries are asked in tasks, as on the Catalog page, so the
  # wizard keeps answering events while a slow one is still fetching.
  @impl true
  def handle_info(:load_curated, socket) do
    sources = Homelab.Config.application_catalogs()

    {:noreply,
     socket
     |> assign(curated_status: :loading, curated_failures: [])
     |> start_async(:load_curated, fn -> Lookup.browse(sources) end)}
  end

  def handle_info({:do_search, query}, socket) do
    registries = socket.assigns.registries

    {:noreply,
     socket
     |> assign(search_loading: true, search_failures: [], search_failed: nil)
     |> start_async(:search, fn -> Lookup.search(registries, query) end)}
  end

  def handle_info({:do_companion_search, query}, socket) do
    registries = socket.assigns.registries

    {:noreply,
     socket
     |> assign(companion_loading: true, companion_failures: [], companion_failed: nil)
     |> start_async(:companion_search, fn -> Lookup.search(registries, query) end)}
  end

  def handle_info({:enrichment_progress, stage}, socket) do
    {:noreply, assign(socket, :enriching, stage)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp apply_discovery(socket, enriched_entry) do
    updated_template =
      merge_template_with_enrichment(socket.assigns.selected_template, enriched_entry)

    # Discovery lands SECONDS after the operator reaches this step, by which time they
    # may already be typing. Rebuilding the env list wholesale from the template threw
    # away everything they had entered -- the form appeared to wipe itself for no
    # reason, mid-keystroke. Ports and volumes were already merged; env was not.
    env_vars = merge_env_vars(socket.assigns.env_vars, build_env_var_list(updated_template))

    existing_port_internals = MapSet.new(socket.assigns.ports, fn p -> p["internal"] end)

    enriched_ports =
      Enum.map(enriched_entry.required_ports, fn port ->
        %{
          "internal" => port["internal"],
          "external" => port["external"],
          "description" => port["description"],
          "role" => port["role"] || "other",
          "protocol" => Access.port_protocol(port),
          "optional" => port["optional"] || false,
          "published" => port["published"] || false
        }
      end)

    new_ports =
      Enum.reject(enriched_ports, fn p ->
        MapSet.member?(existing_port_internals, p["internal"])
      end)

    merged_ports = socket.assigns.ports ++ new_ports

    existing_vol_paths =
      MapSet.new(socket.assigns.volumes, fn v -> v["container_path"] || v["path"] end)

    # Through VolumeSpec: a discovered volume can legitimately carry a type/source (a
    # compose-derived entry does), and rebuilding it from container_path alone would
    # downgrade a folder mount to an empty named volume.
    enriched_vols = VolumeSpec.parse(enriched_entry.required_volumes)

    new_vols =
      Enum.reject(enriched_vols, fn v ->
        MapSet.member?(existing_vol_paths, v["container_path"])
      end)

    merged_vols = socket.assigns.volumes ++ new_vols

    socket
    |> assign(:selected_template, updated_template)
    |> assign(:selected_entry, enriched_entry)
    |> assign(:ports, merged_ports)
    |> assign(:volumes, merged_vols)
    |> assign(:env_vars, env_vars)
    |> assign(:enriching, nil)
    |> recompute_suggestions()
  end

  # --- Async results ---

  # Clearing a search field cancels the search it started; that is not a failure.
  @impl true
  def handle_async(key, {:exit, {:shutdown, :cancel}}, socket)
      when key in [:search, :companion_search],
      do: {:noreply, socket}

  def handle_async(:load_curated, {:ok, results}, socket) do
    {:noreply,
     assign(socket,
       curated_entries: Dedup.deduplicate_entries(Lookup.entries(results)),
       curated_failures: Lookup.failures(results),
       curated_status: :loaded
     )}
  end

  def handle_async(:load_curated, {:exit, reason}, socket) do
    {:noreply, assign(socket, :curated_status, {:failed, reason})}
  end

  def handle_async(:oidc_discovery, {:ok, result}, socket) do
    {:noreply, socket |> assign(:oidc_discovery, result) |> recompute_suggestions()}
  end

  def handle_async(:oidc_discovery, {:exit, reason}, socket) do
    {:noreply,
     socket |> assign(:oidc_discovery, {:error, {:exit, reason}}) |> recompute_suggestions()}
  end

  def handle_async(:search, {:ok, results}, socket) do
    {:noreply,
     assign(socket,
       search_results: Lookup.entries(results),
       search_failures: Lookup.failures(results),
       search_loading: false
     )}
  end

  def handle_async(:search, {:exit, reason}, socket) do
    {:noreply, assign(socket, search_results: [], search_failed: reason, search_loading: false)}
  end

  def handle_async(:companion_search, {:ok, results}, socket) do
    {:noreply,
     assign(socket,
       companion_results: results |> Lookup.entries() |> Enum.take(8),
       companion_failures: Lookup.failures(results),
       companion_loading: false
     )}
  end

  def handle_async(:companion_search, {:exit, reason}, socket) do
    {:noreply,
     assign(socket, companion_results: [], companion_failed: reason, companion_loading: false)}
  end

  def handle_async(:discovery, {:ok, {:ok, enriched_entry}}, socket) do
    {:noreply, apply_discovery(socket, enriched_entry)}
  end

  # Discovery crashed. That is not a deploy failure: nothing extra is known about the
  # image, and the operator configures it by hand. Clearing :enriching is what releases
  # the ports/volumes editors from their skeleton state.
  def handle_async(:discovery, {:exit, reason}, socket) do
    Logger.warning("[DeployWizard] Image inspection failed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:enriching, nil)
     |> put_flash(
       :info,
       "Couldn't inspect that image (#{discovery_failure(reason)}) — configure its ports and volumes by hand below."
     )}
  end

  defp discovery_failure({exception, stacktrace})
       when is_exception(exception) and is_list(stacktrace),
       do: Exception.message(exception)

  defp discovery_failure(reason), do: inspect(reason)

  # --- Render ---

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
      <.page_header id="wizard-header" title="New deployment">
        <:fact :if={@selected_template}>{@selected_template.name}</:fact>
        <:fact :if={effective_image(@selected_template, @image_override)} class="hl-mono">
          {effective_image(@selected_template, @image_override)}
        </:fact>
        <:fact :if={@step == "config" && @enriching}>
          <span id="wizard-discovering" class="hl-row">
            <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-4" /></span>
            Discovering…
          </span>
        </:fact>
        <:actions :if={@step not in ["type", "app"] && @selected_template}>
          <.segmented id="wizard-view-mode" label="View">
            <:option
              selected={@view_mode == :form}
              phx-click="set_view_mode"
              phx-value-mode="form"
            >
              Form
            </:option>
            <:option
              selected={@view_mode == :visual}
              phx-click="set_view_mode"
              phx-value-mode="visual"
            >
              Visual
            </:option>
          </.segmented>
        </:actions>
      </.page_header>

      <%= if visual_mode?(@view_mode, @selected_template) do %>
        <.visual_editor_panel
          domain_preview={@domain_preview}
          additional_domains={@additional_domains}
          selected_template={@selected_template}
          ports={@ports}
          volumes={@volumes}
          env_vars={@env_vars}
          domain={@domain}
          exposure_mode={@exposure_mode}
          tenant_id={@tenant_id}
          tenants={@tenants}
          compose_services={@compose_services}
          deploy_type={@deploy_type}
          adv_memory_mb={@adv_memory_mb}
          adv_cpu_shares={@adv_cpu_shares}
          adv_routed_port={@adv_routed_port}
          adv_restart_policy={@adv_restart_policy}
          adv_sticky={@adv_sticky}
          adv_backend_scheme={@adv_backend_scheme}
          adv_capabilities_add={@adv_capabilities_add}
          adv_devices={@adv_devices}
          adv_sysctls={@adv_sysctls}
        />
      <% else %>
        <.stepper
          id="wizard-steps"
          label="Deployment steps"
          steps={step_labels()}
          current={step_number(@step)}
        />

        <.step_type :if={@step == "type"} />
        <.step_app
          :if={@step == "app"}
          deploy_type={@deploy_type}
          curated_entries={@curated_entries}
          curated_status={@curated_status}
          curated_failures={@curated_failures}
          search_query={@search_query}
          search_results={@search_results}
          search_loading={@search_loading}
          search_failures={@search_failures}
          search_failed={@search_failed}
          compose_yaml={@compose_yaml}
          compose_project_dir={@compose_project_dir}
          compose_error={@compose_error}
          compose_services={@compose_services}
          custom_image={@custom_image}
          custom_name={@custom_name}
        />
        <.step_network
          :if={@step == "network"}
          deploy_type={@deploy_type}
          selected_template={@selected_template}
          domain={@domain}
          domain_preview={@domain_preview}
          access={@access}
          auth={@auth}
          exposure_mode={@exposure_mode}
          tenant_id={@tenant_id}
          tenants={@tenants}
          network_parent_id={@network_parent_id}
          netns_candidates={@netns_candidates}
          additional_domains={@additional_domains}
        />
        <.step_config
          :if={@step == "config"}
          deploy_type={@deploy_type}
          selected_template={@selected_template}
          selected_entry={@selected_entry}
          enriching={@enriching}
          exposure_mode={@exposure_mode}
          ports={@ports}
          adv_routed_port={@adv_routed_port}
          volumes={@volumes}
          known_volumes={@known_volumes}
          known_volumes_error={@known_volumes_error}
          tenant_id={@tenant_id}
          tenants={@tenants}
          env_vars={@env_vars}
          revealed_env={@revealed_env}
          db_suggestions={@db_suggestions}
          infra_suggestions={@infra_suggestions}
          compose_services={@compose_services}
          companion_query={@companion_query}
          companion_results={@companion_results}
          companion_loading={@companion_loading}
          companion_failures={@companion_failures}
          companion_failed={@companion_failed}
        />
        <.step_review
          :if={@step == "review"}
          deploy_type={@deploy_type}
          selected_template={@selected_template}
          ports={@ports}
          volumes={@volumes}
          env_vars={@env_vars}
          revealed_env={@revealed_env}
          domain={@domain}
          exposure_mode={@exposure_mode}
          tenant_id={@tenant_id}
          tenants={@tenants}
          compose_services={@compose_services}
          image_override={@image_override}
          access={@access}
          auth={@auth}
          adv_memory_mb={@adv_memory_mb}
          adv_cpu_shares={@adv_cpu_shares}
          adv_routed_port={@adv_routed_port}
          adv_restart_policy={@adv_restart_policy}
          adv_sticky={@adv_sticky}
          adv_backend_scheme={@adv_backend_scheme}
          adv_capabilities_add={@adv_capabilities_add}
          adv_devices={@adv_devices}
          adv_sysctls={@adv_sysctls}
        />
      <% end %>

      <:footer>
        <.wizard_footer
          step={@step}
          visual={visual_mode?(@view_mode, @selected_template)}
          deploy_type={@deploy_type}
          selected_template={@selected_template}
          compose_services={@compose_services}
          tenant={selected_tenant(@tenants, @tenant_id)}
          domain={@domain}
          access={@access}
        />
      </:footer>
    </Layouts.app>
    """
  end

  # ============================================================
  # Frame: steps and the action bar
  # ============================================================

  defp step_labels, do: ~w(Type Application Network Configure Review)

  defp step_number(step), do: Enum.find_index(@steps, &(&1 == step)) + 1

  defp visual_mode?(view_mode, selected_template),
    do: view_mode == :visual and selected_template != nil

  defp selected_tenant(tenants, tenant_id),
    do: Enum.find(tenants, fn t -> to_string(t.id) == to_string(tenant_id) end)

  @deploy_types [
    {"container", "hero-cube", "Container",
     "Deploy a single Docker container from a catalog app, registry search, or custom image.",
     "Most common"},
    {"compose", "hero-document-text", "Compose project",
     "Deploy multiple linked services from a docker-compose.yml file.", "Multi-service"},
    {"stack", "hero-server-stack", "Swarm stack",
     "Deploy a replicated service stack across Docker Swarm nodes.", "Scalable"}
  ]

  defp deploy_types, do: @deploy_types

  defp type_label(type) do
    case List.keyfind(@deploy_types, type, 0) do
      {_type, _icon, title, _sub, _meta} -> title
      nil -> nil
    end
  end

  # What has been chosen so far, after the deployment type: the app, its space, its domain.
  defp summary_parts(assigns) do
    app =
      cond do
        assigns.selected_template -> assigns.selected_template.name
        assigns.compose_services != [] -> count_label(length(assigns.compose_services), "service")
        true -> nil
      end

    domain = if assigns.access == "proxy" and assigns.domain != "", do: assigns.domain

    Enum.reject([app, assigns.tenant && assigns.tenant.name, domain], &is_nil/1)
  end

  attr :step, :string, required: true
  attr :visual, :boolean, required: true
  attr :deploy_type, :string, default: nil
  attr :selected_template, :any, default: nil
  attr :compose_services, :list, required: true
  attr :tenant, :any, default: nil
  attr :domain, :string, required: true
  attr :access, :string, required: true

  defp wizard_footer(assigns) do
    assigns = assign(assigns, :parts, summary_parts(assigns))

    ~H"""
    <div id="wizard-footer" class="hl-savebar">
      <p id="wizard-summary">
        <b :if={type_label(@deploy_type)}>{type_label(@deploy_type)}</b>{Enum.map_join(
          @parts,
          &" · #{&1}"
        )}
      </p>
      <div class="hl-row flex-nowrap">
        <.link id="wizard-cancel" navigate={~p"/catalog"} class="hl-btn">Cancel</.link>
        <button
          :if={@step != "type" and not @visual}
          id="wizard-back"
          type="button"
          phx-click="back"
          class="hl-btn hl-btn-secondary"
        >
          Back
        </button>
        <%= cond do %>
          <% @visual -> %>
            <.button
              id="wizard-deploy"
              type="submit"
              form="visual-deploy-form"
              label="Deploy"
              class="hl-btn hl-btn-primary hl-btn-lifted"
            >
              <.icon name="hero-rocket-launch" class="hl-icon size-4" />
            </.button>
          <% @step == "app" and @deploy_type in ["compose", "stack"] -> %>
            <button
              id="wizard-parse"
              type="submit"
              form="compose-form"
              class="hl-btn hl-btn-primary hl-btn-lifted"
            >
              Parse &amp; continue <.icon name="hero-arrow-right" class="hl-icon size-4" />
            </button>
          <% @step == "network" -> %>
            <button
              id="wizard-next"
              type="button"
              phx-click="go_step"
              phx-value-step="config"
              class="hl-btn hl-btn-primary hl-btn-lifted"
            >
              Next: Configure <.icon name="hero-arrow-right" class="hl-icon size-4" />
            </button>
          <% @step == "config" -> %>
            <button
              id="wizard-next"
              type="button"
              phx-click="go_step"
              phx-value-step="review"
              class="hl-btn hl-btn-primary hl-btn-lifted"
            >
              Next: Review <.icon name="hero-arrow-right" class="hl-icon size-4" />
            </button>
          <% @step == "review" -> %>
            <.button
              id="wizard-deploy"
              type="submit"
              form="deploy-review-form"
              label="Deploy"
              class="hl-btn hl-btn-primary hl-btn-lifted"
            >
              <.icon name="hero-rocket-launch" class="hl-icon size-4" />
            </.button>
          <% true -> %>
        <% end %>
      </div>
    </div>
    """
  end

  defp selected_mark(assigns) do
    ~H"""
    <span class="hl-pill hl-primary"><span class="hl-dot"></span>Selected</span>
    """
  end

  defp count_label(1, noun), do: "1 #{noun}"
  defp count_label(n, noun), do: "#{n} #{noun}s"

  defp registries_failed_title([_one]), do: "A registry could not be searched"
  defp registries_failed_title(_many), do: "Some registries could not be searched"

  defp sources_failed_title([_one]), do: "A catalog source could not be read"
  defp sources_failed_title(_many), do: "Some catalog sources could not be read"

  # Before the first load, and again when a load left nothing listed because it failed.
  defp offer_catalog_load?(:idle, _entries, _failures), do: true
  defp offer_catalog_load?({:failed, _reason}, _entries, _failures), do: true
  defp offer_catalog_load?(:loaded, [], [_ | _]), do: true
  defp offer_catalog_load?(_status, _entries, _failures), do: false

  # ============================================================
  # Step 1: Type Selection
  # ============================================================

  defp step_type(assigns) do
    ~H"""
    <.item_list id="wizard-types">
      <.list_item
        :for={{type, icon, title, sub, meta} <- deploy_types()}
        id={"wizard-type-#{type}"}
        tone="subtle"
        status={title}
        status_icon={icon}
      >
        <:title>{title}</:title>
        <:sub>{sub}</:sub>
        <:meta>{meta}</:meta>
        <:actions>
          <div class="flex w-24 flex-none justify-end">
            <button
              type="button"
              phx-click="select_type"
              phx-value-type={type}
              class="hl-btn hl-btn-sm hl-btn-secondary"
            >
              Choose
            </button>
          </div>
        </:actions>
      </.list_item>
    </.item_list>
    """
  end

  # ============================================================
  # Step 2: App Selection
  # ============================================================

  defp step_app(assigns) do
    ~H"""
    <%= if @deploy_type in ["compose", "stack"] do %>
      <.compose_input
        compose_yaml={@compose_yaml}
        compose_project_dir={@compose_project_dir}
        compose_error={@compose_error}
        compose_services={@compose_services}
      />
    <% else %>
      <.container_app_select
        curated_entries={@curated_entries}
        curated_status={@curated_status}
        curated_failures={@curated_failures}
        search_query={@search_query}
        search_results={@search_results}
        search_loading={@search_loading}
        search_failures={@search_failures}
        search_failed={@search_failed}
        custom_image={@custom_image}
        custom_name={@custom_name}
      />
    <% end %>
    """
  end

  defp container_app_select(assigns) do
    ~H"""
    <div id="wizard-step-app" class="hl-settings">
      <.settings_group id="wizard-search" title="Search registries">
        <.setting_row label="Search for images">
          <form id="wizard-search-form" phx-submit="search" class="hl-row">
            <input
              type="text"
              name="query"
              value={@search_query}
              placeholder="Search for images..."
              aria-label="Search for images"
              class="hl-input"
            />
            <button type="submit" class="hl-btn hl-btn-secondary">Search</button>
          </form>
        </.setting_row>
      </.settings_group>

      <.notice
        :if={!@search_loading && @search_failed}
        id="wizard-search-error"
        tone="error"
        title="The search stopped before the registries answered"
      >
        Search again to retry.
        <:details>{Exception.format_exit(@search_failed)}</:details>
      </.notice>
      <.notice
        :if={!@search_loading && @search_failures != []}
        id="wizard-search-error"
        tone="error"
        title={registries_failed_title(@search_failures)}
      >
        <span :for={failure <- @search_failures} class="block">
          {failure.source}: <span class="hl-mono">{failure.reason}</span>
        </span>
      </.notice>

      <section :if={@search_loading || @search_results != []} id="wizard-search-results">
        <.section_heading title="Results">
          <:actions>
            <span :if={!@search_loading} class="hl-subtle">
              {count_label(length(@search_results), "result")}
            </span>
          </:actions>
        </.section_heading>
        <div class="max-h-96 overflow-y-auto rounded-md">
          <.item_list>
            <div :if={@search_loading} id="wizard-search-loading" class="hl-item">
              <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-4" /></span>
              <span class="hl-subtle">Searching…</span>
            </div>
            <.list_item
              :for={
                {entry, idx} <- if(@search_loading, do: [], else: Enum.with_index(@search_results))
              }
              id={"wizard-result-#{idx}"}
              tone="subtle"
              status={entry.name}
              status_icon="hero-cube"
            >
              <:title>{entry.name}</:title>
              <:sub :if={entry.namespace || entry.description}>
                {[entry.namespace, entry.description] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")}
              </:sub>
              <:actions>
                <div class="flex w-24 flex-none justify-end">
                  <button
                    type="button"
                    phx-click="select_entry"
                    phx-value-entry={encode_entry(entry)}
                    class="hl-btn hl-btn-sm hl-btn-secondary"
                  >
                    Select
                  </button>
                </div>
              </:actions>
            </.list_item>
          </.item_list>
        </div>
      </section>

      <form id="wizard-custom-form" phx-submit="select_custom">
        <.settings_group id="wizard-custom" title="Custom image">
          <.setting_row label="Image">
            <input
              type="text"
              name="image"
              value={@custom_image}
              placeholder="nginx:latest or ghcr.io/owner/repo:tag"
              aria-label="Image"
              class="hl-input hl-mono"
            />
          </.setting_row>
          <.setting_row label="Display name">
            <div class="hl-row">
              <input
                type="text"
                name="name"
                value={@custom_name}
                placeholder="Display name"
                aria-label="Display name"
                class="hl-input"
              />
              <button type="submit" class="hl-btn hl-btn-secondary">Use this image</button>
            </div>
          </.setting_row>
        </.settings_group>
      </form>

      <.settings_group id="wizard-catalog" title="Browse catalog">
        <.setting_row label="Catalog apps">
          <button
            :if={offer_catalog_load?(@curated_status, @curated_entries, @curated_failures)}
            type="button"
            phx-click="load_curated"
            class="hl-btn hl-btn-secondary"
          >
            Load catalog
          </button>
          <span
            :if={@curated_status == :loading}
            id="wizard-catalog-loading"
            class="hl-row hl-subtle"
          >
            <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-4" /></span>
            Loading catalog...
          </span>
          <span :if={@curated_entries != []} class="hl-subtle">
            {count_label(length(@curated_entries), "app")}
          </span>
          <span
            :if={@curated_status == :loaded && @curated_entries == [] && @curated_failures == []}
            id="wizard-catalog-none"
            class="hl-subtle"
          >
            The catalog sources list no apps. Enable more under <.link navigate={
              ~p"/settings?section=catalog"
            }>Settings → Catalog</.link>.
          </span>
        </.setting_row>
        <div :if={match?({:failed, _}, @curated_status)} class="px-6 pb-4">
          <.notice id="wizard-catalog-error" tone="error" title="Could not load the catalog">
            Load it again to retry.
            <:details>{Exception.format_exit(elem(@curated_status, 1))}</:details>
          </.notice>
        </div>
        <div :if={@curated_failures != []} class="px-6 pb-4">
          <.notice
            id="wizard-catalog-error"
            tone="error"
            title={sources_failed_title(@curated_failures)}
          >
            <span :for={failure <- @curated_failures} class="block">
              {failure.source}: <span class="hl-mono">{failure.reason}</span>
            </span>
          </.notice>
        </div>
        <div :if={@curated_entries != []} id="wizard-catalog-entries" class="max-h-96 overflow-y-auto">
          <div
            :for={{entry, idx} <- Enum.with_index(@curated_entries)}
            id={"wizard-catalog-entry-#{idx}"}
            class="hl-item"
          >
            <span class="hl-item-status hl-ink-subtle">
              <img :if={entry.logo_url} src={entry.logo_url} alt="" class="size-5 object-contain" />
              <.icon :if={!entry.logo_url} name="hero-cube" class="hl-icon size-5" />
            </span>
            <div class="hl-item-text">
              <div class="hl-item-title">{entry.name}</div>
              <div :if={entry.description} class="hl-item-sub">{entry.description}</div>
            </div>
            <div class="flex w-24 flex-none justify-end">
              <button
                type="button"
                phx-click="select_entry"
                phx-value-entry={encode_entry(entry)}
                class="hl-btn hl-btn-sm hl-btn-secondary"
              >
                Select
              </button>
            </div>
          </div>
        </div>
      </.settings_group>
    </div>
    """
  end

  defp compose_input(assigns) do
    ~H"""
    <form id="compose-form" phx-submit="parse_compose" class="hl-settings">
      <.settings_group
        id="wizard-compose"
        title="Paste your docker-compose.yml"
        description="We'll parse and extract all services, ports, volumes, and environment variables."
      >
        <div class="px-6 py-4">
          <textarea
            name="compose_yaml"
            rows="16"
            placeholder="version: '3'\nservices:\n  web:\n    image: nginx:latest\n    ports:\n      - '80:80'"
            aria-label="docker-compose.yml"
            class="hl-input hl-mono h-auto resize-y py-3"
          >{@compose_yaml}</textarea>
        </div>
        <.setting_row
          label="Project directory on the host"
          help="Optional. The directory this compose file lives in. Compose resolves relative folder mounts (./data) against it, and prefixes named volumes with its basename — so without it we cannot tell which host directory or which volume your data is actually in, and you will be asked for each path by hand."
        >
          <input
            type="text"
            name="project_dir"
            value={@compose_project_dir}
            placeholder="/home/you/homelab"
            aria-label="Project directory on the host"
            class="hl-input hl-mono"
          />
        </.setting_row>
      </.settings_group>

      <.notice :if={@compose_error} id="wizard-compose-error" tone="error" title={@compose_error}>
        Fix the file above and parse it again.
      </.notice>

      <section :if={@compose_services != []} id="wizard-compose-services">
        <.section_heading title={"#{count_label(length(@compose_services), "service")} detected"} />
        <.item_list>
          <.list_item
            :for={svc <- @compose_services}
            tone="subtle"
            status={svc[:name]}
            status_icon="hero-cube"
          >
            <:title><span class="hl-mono">{svc[:name]}</span></:title>
            <:sub>{svc[:image]}</:sub>
          </.list_item>
        </.item_list>
      </section>
    </form>
    """
  end

  # ============================================================
  # Step 3: Configuration
  # ============================================================

  defp step_config(assigns) do
    # The tenant, for the name a managed volume will be given: it is chosen on the step
    # before this one, so by here it is known.
    assigns = assign(assigns, :tenant, selected_tenant(assigns.tenants, assigns.tenant_id))

    ~H"""
    <div id="wizard-step-config" class="hl-settings">
      <section :if={@deploy_type == "compose" && @compose_services != []} id="wizard-companions">
        <.section_heading title="Companion services" />
        <.item_list>
          <.list_item
            :for={svc <- @compose_services}
            id={"wizard-companion-#{svc[:name]}"}
            tone="subtle"
            status={svc[:name]}
            status_icon="hero-cube"
          >
            <:title><span class="hl-mono">{svc[:name]}</span></:title>
            <:sub>{svc[:image]}</:sub>
            <:meta :if={svc[:depends_on] != []}>
              depends on: {Enum.join(svc[:depends_on], ", ")}
            </:meta>
            <:actions>
              <button
                type="button"
                phx-click="remove_companion_service"
                phx-value-name={svc[:name]}
                aria-label={"Remove #{svc[:name]}"}
                class="hl-btn hl-btn-icon"
              >
                <.icon name="hero-x-mark" class="hl-icon size-4" />
              </button>
            </:actions>
          </.list_item>
        </.item_list>
      </section>

      <.form
        for={to_form(%{})}
        id="config-form"
        phx-change="config_changed"
        phx-submit="config_changed"
        class="contents"
      >
        <section id="wizard-ports">
          <.section_heading title="Ports">
            <:actions>
              <div class="hl-row">
                <.section_enrichment_badge stage={@enriching} affects="inspecting" />
                <button
                  type="button"
                  phx-click="add_port"
                  class="hl-btn hl-btn-sm hl-btn-secondary"
                >
                  <.icon name="hero-plus" class="hl-icon size-4" />Add port
                </button>
              </div>
            </:actions>
          </.section_heading>
          <p :if={@exposure_mode == "host"} class="hl-subtle mb-3">
            Host-ports access: each listed port binds to the host. Set the host port for each.
          </p>
          <p :if={@exposure_mode == "host_network"} class="hl-subtle mb-3">
            Host-network access: the container listens on these ports
            <span class="text-ink">on the host itself</span>
            — there is nothing to map, so no host port to set. They're listed here for the
            healthcheck and for your own record.
          </p>
          <p :if={@exposure_mode not in ["host", "host_network"]} class="hl-subtle mb-3">
            These are the container's ports. They're reached through the reverse proxy — choose
            <span class="text-ink">Host ports</span>
            access on the previous step to bind them to the host.
          </p>
          <%!-- Placeholder for rows still being discovered — never for the editor. --%>
          <.skeleton_rows :if={@enriching == "inspecting" && @ports == []} count={2} />
          <.table_well
            :if={@ports != []}
            id="wizard-ports-rows"
            rows={Enum.with_index(@ports)}
            row_id={fn {_port, idx} -> "wizard-port-#{idx}" end}
          >
            <:col :let={{port, idx}} label="Container port">
              <input
                type="text"
                name={"ports[#{idx}][internal]"}
                value={port["internal"] || ""}
                placeholder="80"
                aria-label={"Container port #{idx + 1}"}
                class="hl-input hl-mono"
              />
              <div :if={port["description"] not in [nil, ""]} class="hl-subtle mt-1">
                {port["description"]}
              </div>
              <%!-- A UDP port cannot be reached through Traefik, whose http services
                 speak TCP only. Said at the point of choice rather than left to be
                 discovered after a clean-looking deploy that routes nothing. --%>
              <div
                :if={Access.udp?(port) && @exposure_mode not in ~w(host host_network)}
                class="hl-subtle mt-1 text-warning-text"
              >
                UDP is not proxied — use Host ports access to publish it.
              </div>
              <div
                :if={wizard_guarded_port?(port, @adv_routed_port, @exposure_mode, @ports)}
                class="hl-subtle mt-1"
              >
                Routed — reached through the proxy's access check
              </div>
              <%!-- Host-ports access binds every listed port, so there is nothing to
                 tick -- the host port is the only open question. --%>
              <input
                :if={@exposure_mode == "host"}
                type="hidden"
                name={"ports[#{idx}][published]"}
                value="true"
              />
              <input
                :if={@exposure_mode not in ~w(host public sso_protected private)}
                type="hidden"
                name={"ports[#{idx}][external]"}
                value={port["external"] || port["internal"]}
              />
            </:col>
            <:col :let={{port, idx}} label="Protocol">
              <select
                name={"ports[#{idx}][protocol]"}
                aria-label={"Protocol for port #{idx + 1}"}
                class="hl-input"
              >
                <option
                  :for={proto <- ~w(tcp udp)}
                  value={proto}
                  selected={proto == Access.port_protocol(port)}
                >
                  {String.upcase(proto)}
                </option>
              </select>
            </:col>
            <:col :let={{port, idx}} label="Role">
              <select
                name={"ports[#{idx}][role]"}
                aria-label={"Role for port #{idx + 1}"}
                class="hl-input"
              >
                <option
                  :for={{label, value} <- PortRoles.available_roles()}
                  value={value}
                  selected={value == (port["role"] || "other")}
                >
                  {label}
                </option>
              </select>
            </:col>
            <%!-- A proxied app binds the ports Traefik is NOT carrying, per port: a git
               server's web UI belongs behind the proxy and its SSH port cannot go there at
               all. The routed port is excluded on a protected app -- the auth is
               middleware on the ROUTE, so a host binding on that port would be the app
               with nothing in front of it. --%>
            <:col
              :let={{port, idx}}
              :if={@exposure_mode in ~w(public sso_protected private)}
              label="Publish on host"
            >
              <.form_switch
                name={"ports[#{idx}][published]"}
                checked={
                  port["published"] in [true, "true"] and
                    not wizard_guarded_port?(port, @adv_routed_port, @exposure_mode, @ports)
                }
                disabled={wizard_guarded_port?(port, @adv_routed_port, @exposure_mode, @ports)}
                label={"Publish port #{idx + 1} on the host"}
              />
            </:col>
            <:col
              :let={{port, idx}}
              :if={@exposure_mode in ~w(host public sso_protected private)}
              label="Host port"
            >
              <input
                type="text"
                name={"ports[#{idx}][external]"}
                value={port["external"] || port["internal"]}
                placeholder={port["internal"]}
                title="The host port this container port binds to when published."
                aria-label={"Host port for port #{idx + 1}"}
                class="hl-input hl-mono w-24"
              />
            </:col>
            <:action :let={{_port, idx}}>
              <button
                type="button"
                phx-click="remove_port"
                phx-value-index={idx}
                aria-label={"Remove port #{idx + 1}"}
                class="hl-btn hl-btn-icon"
              >
                <.icon name="hero-x-mark" class="hl-icon size-4" />
              </button>
            </:action>
          </.table_well>
        </section>

        <section id="wizard-volumes">
          <.section_heading title="Volumes">
            <:actions>
              <div class="hl-row">
                <.section_enrichment_badge stage={@enriching} affects="inspecting" />
                <button
                  type="button"
                  phx-click="add_volume"
                  class="hl-btn hl-btn-sm hl-btn-secondary"
                >
                  <.icon name="hero-plus" class="hl-icon size-4" />Add volume
                </button>
              </div>
            </:actions>
          </.section_heading>
          <.notice
            :if={@known_volumes_error}
            id="wizard-volumes-list-error"
            tone="error"
            title="Could not read this host's volumes from Docker"
          >
            Deploying is refused until it answers: that list decides whether a shared volume
            belongs to another app.
            <:details>{inspect(@known_volumes_error)}</:details>
          </.notice>
          <%!-- The skeleton stands in for rows we are still DISCOVERING; it must never
                stand in for the editor itself. Gating the whole card on enrichment left
                an operator staring at a shimmer with no way to add a volume, and if
                enrichment never finished, that was permanent. --%>
          <.skeleton_rows :if={@enriching == "inspecting" && @volumes == []} count={1} />
          <.table_well
            :if={@volumes != []}
            id="wizard-volumes-rows"
            rows={Enum.with_index(@volumes)}
            row_id={fn {_vol, idx} -> "wizard-volume-#{idx}" end}
          >
            <%!-- The row posts its KIND, not Docker's mount type: a managed and a shared
                  volume are both `type: "volume"` and differ only in whether the name is
                  set, which no single control can say. --%>
            <:col :let={{vol, idx}} label="Storage">
              <input
                type="hidden"
                name={"volumes[#{idx}][borrowed]"}
                value={to_string(vol["borrowed"] == true)}
              />
              <select
                name={"volumes[#{idx}][kind]"}
                aria-label={"Storage for volume #{idx + 1}"}
                class="hl-input w-36"
              >
                <option value="managed" selected={VolumeSpec.kind(vol) == "managed"}>
                  Managed
                </option>
                <option value="shared" selected={VolumeSpec.kind(vol) == "shared"}>
                  Shared volume
                </option>
                <option value="bind" selected={VolumeSpec.kind(vol) == "bind"}>
                  Folder
                </option>
              </select>
            </:col>
            <%!-- An existing volume is reachable here, not only after deploying. An app
                  that reads a library another app already owns — one media tree behind
                  Plex and Sonarr — had to be deployed against an empty derived volume
                  first and re-pointed from the storage page afterwards, which is a
                  recreate and a wrong first boot for something the operator knew at
                  deploy time. --%>
            <:col :let={{vol, idx}} label="Source">
              <%!-- A managed volume is not named by the operator — the name follows the
                    mount path — so the row shows the name it will get rather than a box
                    that reads as an invitation to type a different one. Typing one there
                    made the row a different kind of mount without saying so. --%>
              <span
                :if={VolumeSpec.kind(vol) == "managed"}
                class="hl-mono text-ink"
                title="Docker owns this volume and it is named after the mount path"
              >
                {managed_volume_name(vol, @tenant, @selected_template, @compose_services)}
              </span>
              <%!-- Picked from a list rather than spelled out, because a name that matches
                    no volume on this host is not a shared volume at all: Docker mints an
                    empty one under it and the app comes up with no data. Required, so a
                    row switched to shared and left unpicked cannot deploy as a silent
                    managed one — with no name the two are the same row by the time it
                    reaches the server. The row's own volume is always an option, so a
                    compose file naming one this host does not have yet keeps it. --%>
              <select
                :if={VolumeSpec.kind(vol) == "shared"}
                name={"volumes[#{idx}][source]"}
                required
                aria-label={volume_source_label("shared")}
                class="hl-input hl-mono"
              >
                <option value="" selected={vol["source"] in [nil, ""]}>
                  Choose a volume…
                </option>
                <option
                  :for={name <- shared_volume_options(vol, @known_volumes)}
                  value={name}
                  selected={vol["source"] == name}
                >
                  {name}
                </option>
              </select>
              <input
                :if={VolumeSpec.kind(vol) == "bind"}
                type="text"
                name={"volumes[#{idx}][source]"}
                value={vol["source"] || ""}
                placeholder="/home/you/.homelab/app/data"
                aria-label={volume_source_label("bind")}
                class="hl-input hl-mono"
              />
              <div :if={VolumeSpec.kind(vol) == "bind"} class="hl-subtle mt-1">
                Mounts a directory that already exists on the host — the data stays where
                it is. Must be an absolute path: Docker reads a bare name as a named
                volume and would mount an empty one instead.
              </div>
              <div :if={VolumeSpec.kind(vol) == "managed"} class="hl-subtle mt-1">
                A new volume of this app's own. Docker creates it empty on first mount and
                names it after the mount path.
              </div>
              <%!-- The two answers a chosen name can have, said out loud. They differ in
                    what the app OWNS, and the difference is invisible otherwise: the
                    dropdown will not offer a volume this host does not have, but a compose
                    file or a catalog entry can still arrive naming one, and Docker mints
                    that empty at first mount with nothing to suggest the app is not
                    looking at the data the operator meant. --%>
              <div
                :if={VolumeSpec.kind(vol) == "shared" && vol["source"] in @known_volumes}
                class="hl-subtle mt-1"
              >
                Borrows the existing <span class="hl-mono">{vol["source"]}</span>
                — one library serving several apps. Removing this app later leaves that
                data where it is.
              </div>
              <div
                :if={
                  !@known_volumes_error && VolumeSpec.kind(vol) == "shared" &&
                    vol["source"] not in [nil, ""] && vol["source"] not in @known_volumes
                }
                class="hl-subtle mt-1 text-warning-text"
              >
                No volume named <span class="hl-mono">{vol["source"]}</span>
                on this host yet. Docker creates it empty on first mount and this app
                owns it — pick another from the list if you meant an existing one.
              </div>
            </:col>
            <:col :let={{vol, idx}} label="Container path">
              <input
                type="text"
                name={"volumes[#{idx}][container_path]"}
                value={vol["path"] || vol["container_path"] || ""}
                placeholder="/data"
                aria-label={"Container path for volume #{idx + 1}"}
                class="hl-input hl-mono"
              />
              <div :if={vol["description"] not in [nil, ""]} class="hl-subtle mt-1">
                {vol["description"]}
              </div>
            </:col>
            <%!-- Whether the container may write through this mount, decided at DEPLOY
                  time. There was no control here at all, so every mount came up writable
                  — including a compose service that declared `:ro`, whose flag the parser
                  captured and this form then dropped. --%>
            <:col :let={{vol, idx}} label="Read-only">
              <.form_switch
                name={"volumes[#{idx}][read_only]"}
                checked={vol["read_only"] in [true, "true"]}
                label={"Mount volume #{idx + 1} read-only"}
              />
            </:col>
            <:action :let={{_vol, idx}}>
              <button
                type="button"
                phx-click="remove_volume"
                phx-value-index={idx}
                aria-label={"Remove volume #{idx + 1}"}
                class="hl-btn hl-btn-icon"
              >
                <.icon name="hero-x-mark" class="hl-icon size-4" />
              </button>
            </:action>
          </.table_well>
        </section>

        <section id="wizard-env">
          <.section_heading title="Environment variables">
            <:actions>
              <div class="hl-row">
                <.section_enrichment_badge stage={@enriching} affects="scanning" />
                <span :if={@enriching && @env_vars != []} class="hl-row hl-subtle">
                  <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-4" /></span>
                  Discovering…
                </span>
                <span :if={!@enriching} class="hl-subtle">{env_count_label(@env_vars)}</span>
              </div>
            </:actions>
          </.section_heading>

          <%= if @enriching && @env_vars == [] do %>
            <.skeleton_rows count={3} />
            <p class="hl-subtle mt-2 text-center">Scanning...</p>
          <% else %>
            <div
              :if={@env_vars == [] && !@enriching}
              id="wizard-env-empty"
              class="hl-table-well px-4 py-6 text-center"
            >
              <p class="hl-subtle">No environment variables configured yet.</p>
            </div>

            <.table_well
              :if={@env_vars != []}
              id="wizard-env-rows"
              rows={Enum.with_index(@env_vars)}
              row_id={fn {_env, idx} -> "wizard-env-#{idx}" end}
            >
              <:col :let={{env, idx}} label="Variable">
                <input
                  type="text"
                  name={"env[#{idx}][key]"}
                  value={env["key"]}
                  placeholder="VARIABLE_NAME"
                  aria-label={"Name of variable #{idx + 1}"}
                  class="hl-input hl-mono"
                />
              </:col>
              <:col :let={{env, idx}} label="Value">
                <.secret_input
                  name={"env[#{idx}][value]"}
                  value={env["value"]}
                  secret={env_secret?(env)}
                  revealed={MapSet.member?(@revealed_env, idx)}
                  toggle="toggle_env_visibility"
                  toggle_value={idx}
                  field_label={env["key"]}
                  placeholder={if(env["required"], do: "Required", else: "")}
                  class={[
                    "hl-input hl-mono",
                    env["required"] && env["value"] in [nil, ""] && "border-warning"
                  ]}
                />
              </:col>
              <:col :let={{env, idx}} label="Secret">
                <.switch
                  id={"wizard-env-secret-#{idx}"}
                  checked={env_secret?(env)}
                  label={"#{if env["key"] == "", do: "New variable", else: env["key"]} is secret"}
                  phx-click="toggle_env_secret"
                  phx-value-index={idx}
                />
              </:col>
              <:action :let={{env, idx}}>
                <button
                  type="button"
                  phx-click="remove_env_var"
                  phx-value-index={idx}
                  aria-label={"Remove #{env["key"]}"}
                  class="hl-btn hl-btn-icon"
                >
                  <.icon name="hero-x-mark" class="hl-icon size-4" />
                </button>
              </:action>
            </.table_well>

            <div :if={!@enriching} class="hl-row mt-3">
              <button
                type="button"
                phx-click="add_env_var"
                class="hl-btn hl-btn-sm hl-btn-secondary"
              >
                <.icon name="hero-plus" class="hl-icon size-4" />Add variable
              </button>
            </div>
          <% end %>
        </section>

        <div :if={@db_suggestions != [] && !@enriching} id="wizard-db-suggestions" class="hl-stack">
          <.db_suggestion_card :for={suggestion <- @db_suggestions} suggestion={suggestion} />
        </div>

        <section :if={@infra_suggestions != [] && !@enriching} id="wizard-infra">
          <.section_heading title="Smart auto-fill">
            <:actions>
              <div class="hl-row">
                <span class="hl-subtle">{length(@infra_suggestions)} detected</span>
                <button
                  :if={length(@infra_suggestions) > 1}
                  type="button"
                  phx-click="apply_all_infra"
                  class="hl-btn hl-btn-sm hl-btn-secondary"
                >
                  <.icon name="hero-bolt" class="hl-icon size-4" />Apply all
                </button>
              </div>
            </:actions>
          </.section_heading>
          <.item_list>
            <.infra_suggestion_row :for={suggestion <- @infra_suggestions} suggestion={suggestion} />
          </.item_list>
        </section>

        <.settings_group :if={!@enriching} id="wizard-companion-add" title="Add companion service">
          <.setting_row
            label="Companion service"
            help="Search the catalog or enter a custom image."
          >
            <div class="hl-row">
              <div class="relative min-w-0 flex-1">
                <input
                  type="text"
                  phx-keyup="companion_search"
                  phx-debounce="300"
                  value={@companion_query}
                  placeholder="Search for redis, postgres, nginx..."
                  aria-label="Search the catalog"
                  class="hl-input"
                />
                <span :if={@companion_loading} class="hl-spin absolute right-2.5 top-2.5">
                  <.icon name="hero-arrow-path" class="hl-icon size-4" />
                </span>
              </div>
              <button
                :if={@companion_query != "" && @companion_results == []}
                type="button"
                phx-click="add_companion_custom"
                phx-value-image={@companion_query}
                class="hl-btn hl-btn-secondary"
              >
                <.icon name="hero-plus" class="hl-icon size-4" />Add as image
              </button>
            </div>
          </.setting_row>
          <div
            :if={@companion_results != []}
            id="wizard-companion-results"
            class="max-h-48 overflow-y-auto"
          >
            <div
              :for={{entry, idx} <- Enum.with_index(@companion_results)}
              id={"wizard-companion-result-#{idx}"}
              class="hl-item"
            >
              <span class="hl-item-status hl-ink-subtle">
                <img :if={entry.logo_url} src={entry.logo_url} alt="" class="size-5 object-contain" />
                <.icon :if={!entry.logo_url} name="hero-cube" class="hl-icon size-5" />
              </span>
              <div class="hl-item-text">
                <div class="hl-item-title">{entry.name}</div>
                <div class="hl-item-sub hl-mono">{entry.full_ref}</div>
              </div>
              <div class="flex w-24 flex-none justify-end">
                <button
                  type="button"
                  phx-click="add_companion_entry"
                  phx-value-entry={encode_entry(entry)}
                  class="hl-btn hl-btn-sm hl-btn-secondary"
                >
                  Add
                </button>
              </div>
            </div>
          </div>
          <div :if={!@companion_loading && @companion_failed} class="px-6 pb-4">
            <.notice
              id="wizard-companion-error"
              tone="error"
              title="The search stopped before the registries answered"
            >
              Type again to retry, or use "Add as image".
              <:details>{Exception.format_exit(@companion_failed)}</:details>
            </.notice>
          </div>
          <div :if={!@companion_loading && @companion_failures != []} class="px-6 pb-4">
            <.notice
              id="wizard-companion-error"
              tone="error"
              title={registries_failed_title(@companion_failures)}
            >
              <span :for={failure <- @companion_failures} class="block">
                {failure.source}: <span class="hl-mono">{failure.reason}</span>
              </span>
            </.notice>
          </div>
          <p
            :if={
              @companion_query != "" && !@companion_loading && @companion_results == [] &&
                @companion_failures == [] && !@companion_failed
            }
            id="wizard-companion-none"
            class="hl-subtle px-6 pb-4"
          >
            No catalog results. Use "Add as image" to add
            <code class="hl-mono">{@companion_query}</code>
            directly.
          </p>
        </.settings_group>
      </.form>
    </div>
    """
  end

  defp env_count_label(env_vars) do
    secrets = Enum.count(env_vars, &env_secret?/1)
    count = count_label(length(env_vars), "variable")
    if secrets > 0, do: "#{count} · #{count_label(secrets, "secret")}", else: count
  end

  defp db_suggestion_card(assigns) do
    has_missing? = assigns.suggestion.missing_keys != []
    resolved? = Map.get(assigns.suggestion, :resolved?, false)
    assigns = assign(assigns, :has_missing?, has_missing?) |> assign(:resolved?, resolved?)

    ~H"""
    <div
      id={"wizard-db-#{@suggestion.db_type}"}
      class={["hl-notice", if(@resolved?, do: "hl-success", else: "hl-warning")]}
    >
      <.icon
        name={if(@resolved?, do: "hero-check-circle", else: @suggestion.icon)}
        class="hl-icon size-4"
      />
      <div class="min-w-0 flex-1">
        <div class="hl-row">
          <strong :if={@resolved?}>{@suggestion.label} companion added</strong>
          <strong :if={!@resolved?}>{@suggestion.label} dependency detected</strong>
          <.pill :if={@resolved?} tone="success">Configured</.pill>
          <.pill :if={!@resolved? && @has_missing?} tone="warning">
            {length(@suggestion.missing_keys)} unconfigured
          </.pill>
        </div>
        <p :if={@resolved?}>
          Companion {@suggestion.label} will deploy with shared credentials.
        </p>
        <p :if={!@resolved?}>
          References <code :for={key <- @suggestion.matched_keys} class="hl-mono mr-1">{key}</code>
        </p>
      </div>
      <div :if={!@resolved?} class="hl-row flex-none flex-nowrap">
        <button
          type="button"
          phx-click="add_companion_db"
          phx-value-db-type={@suggestion.db_type}
          class="hl-btn hl-btn-sm hl-btn-primary"
        >
          <.icon name="hero-plus" class="hl-icon size-4" />Add {@suggestion.label}
        </button>
        <button
          :if={@has_missing?}
          type="button"
          phx-click="wire_db_secrets"
          phx-value-db-type={@suggestion.db_type}
          class="hl-btn hl-btn-sm hl-btn-secondary"
        >
          <.icon name="hero-key" class="hl-icon size-4" />Secrets only
        </button>
      </div>
    </div>
    """
  end

  defp infra_suggestion_row(assigns) do
    fill_count = map_size(assigns.suggestion.fills)
    assigns = assign(assigns, :fill_count, fill_count)

    ~H"""
    <.list_item
      id={"wizard-infra-#{@suggestion.id}"}
      tone="subtle"
      status={@suggestion.label}
      status_icon={@suggestion.icon}
    >
      <:title>{@suggestion.label}</:title>
      <:sub>
        {@suggestion.description} ·
        <span class="hl-mono">{Enum.join(@suggestion.matched_keys, " ")}</span>
      </:sub>
      <:meta>{count_label(@fill_count, "value")}</:meta>
      <:actions>
        <div class="flex w-24 flex-none justify-end">
          <button
            type="button"
            phx-click="apply_infra"
            phx-value-infra-id={@suggestion.id}
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            <.icon name="hero-bolt" class="hl-icon size-4" />Apply
          </button>
        </div>
      </:actions>
    </.list_item>
    """
  end

  # ============================================================
  # Step 4: Networking
  # ============================================================

  defp step_network(assigns) do
    ~H"""
    <div id="wizard-step-network" class="hl-settings">
      <.form
        for={to_form(%{"tenant_id" => @tenant_id || "", "domain" => @domain || ""}, as: :network)}
        id="network-form"
        phx-change="update_network"
      >
        <.settings_group id="wizard-placement" title="Placement">
          <.setting_row label="Space">
            <select id="tenant-select" name="network[tenant_id]" aria-label="Space" class="hl-input">
              <option value="" disabled selected={@tenant_id == nil}>Select a space...</option>
              <option
                :for={tenant <- @tenants}
                value={tenant.id}
                selected={to_string(tenant.id) == to_string(@tenant_id)}
              >
                {tenant.name} ({tenant.slug})
              </option>
            </select>
          </.setting_row>

          <%!-- Domain (only for reverse-proxy access) --%>
          <.setting_row
            :if={@access == "proxy"}
            id="wizard-domain"
            label="Domain"
            help="Optional. Enables reverse proxy routing on ports 80/443. List several, separated by commas or spaces."
          >
            <input
              type="text"
              name="network[domain]"
              value={@domain}
              phx-debounce="300"
              placeholder={
                if(@selected_template,
                  do: "#{@selected_template.slug}.yourdomain.com",
                  else: "app.yourdomain.com"
                )
              }
              aria-label="Domain"
              class="hl-input hl-mono"
            />
            <%!-- Echo back what the field PARSED, not what was typed. A comma-separated
                  value used to be stored whole and became one unbuildable Traefik rule;
                  now it splits, and the operator should be able to see that it did
                  before deploying rather than infer it from a log afterwards. --%>
            <:note :if={@domain_preview != []}>
              <span id="wizard-domain-preview" class="hl-row justify-end">
                <span
                  :for={{host, idx} <- Enum.with_index(@domain_preview)}
                  class={["hl-tag hl-mono", idx == 0 && "hl-info"]}
                >
                  {host}<span :if={idx == 0} class="hl-subtle">main</span>
                </span>
              </span>
            </:note>
          </.setting_row>
          <%!-- A warning, not a block: reaching a VPN client's own control UI is a real
                thing to want, just not what most people typing here mean. --%>
          <div
            :if={@access == "proxy" && netns_donor_domain?(@selected_template, @domain)}
            class="px-6 pb-4"
          >
            <.notice
              id="wizard-domain-donor"
              tone="warning"
              title={"#{@selected_template.name} is a network container"}
            >
              A domain here routes to it rather than to anything running inside its network,
              and attaches it to the proxy network as a second interface its firewall was not
              told about. Apps behind it carry their own domains — leave this blank unless you
              mean to reach {@selected_template.name} itself.
            </.notice>
          </div>

          <%!-- Additional domains: extra hostnames routed to this same container. A
                template can seed a row (Synapse's /.well-known/matrix apex); the host is
                filled from the parent of the domain above once it is typed. --%>
          <.setting_row
            :if={@access == "proxy"}
            id="wizard-additional-domains"
            label="Additional domains"
            help="Optional. Extra names routed to this same container."
          >
            <button type="button" phx-click="wizard_add_domain" class="hl-btn hl-btn-secondary">
              <.icon name="hero-plus" class="hl-icon size-4" />Add domain
            </button>
          </.setting_row>
          <.table_well
            :if={@access == "proxy" && @additional_domains != []}
            id="wizard-additional-domain-rows"
            rows={Enum.with_index(@additional_domains)}
            row_id={fn {_domain, idx} -> "wizard-additional-domain-#{idx}" end}
          >
            <:col :let={{domain, idx}} label="Host">
              <input
                type="text"
                name={"network[domains][#{idx}][host]"}
                value={domain["host"]}
                placeholder="example.com"
                aria-label={"Host of additional domain #{idx + 1}"}
                class="hl-input hl-mono"
              />
            </:col>
            <:col :let={{domain, idx}} label="Path">
              <input
                type="text"
                name={"network[domains][#{idx}][path_prefix]"}
                value={domain["path_prefix"]}
                placeholder="/.well-known/matrix (optional)"
                aria-label={"Path of additional domain #{idx + 1}"}
                class="hl-input hl-mono"
              />
            </:col>
            <:col :let={{domain, idx}} label="Port">
              <input
                type="text"
                inputmode="numeric"
                name={"network[domains][#{idx}][port]"}
                value={domain["port"]}
                placeholder="port"
                aria-label={"Port of additional domain #{idx + 1}"}
                class="hl-input hl-mono w-24"
              />
            </:col>
            <:action :let={{domain, idx}}>
              <button
                type="button"
                phx-click="wizard_remove_domain"
                phx-value-index={idx}
                aria-label={"Remove domain #{domain["host"]}"}
                class="hl-btn hl-btn-icon"
              >
                <.icon name="hero-x-mark" class="hl-icon size-4" />
              </button>
            </:action>
          </.table_well>
          <p
            :if={@access == "proxy" && @additional_domains != []}
            class="hl-subtle px-6 pb-4"
          >
            Route another hostname to this same container. Leave the path blank to send the whole
            host, or scope it — Synapse answers on <code class="hl-mono">matrix.example.com</code>
            while <code class="hl-mono">example.com/.well-known/matrix</code>
            serves only the delegation files, leaving the rest of the apex free. Blank port
            reuses the routed port.
          </p>

          <%!-- Whose network stack this container uses. Offered here rather than only
                after deploying, because an app meant to run behind a VPN must never come
                up outside it even once. With nothing else deployed the select is absent,
                and the help says why rather than leaving the row looking unfinished. --%>
          <.setting_row
            id="wizard-netns"
            label="Share another app’s network"
            help={netns_help(@netns_candidates, @network_parent_id)}
          >
            <select
              :if={@netns_candidates != []}
              id="netns-select"
              name="network[network_parent_id]"
              aria-label="Share another app’s network"
              class="hl-input"
            >
              <option value="" selected={@network_parent_id in [nil, ""]}>
                Its own network (default)
              </option>
              <option
                :for={candidate <- @netns_candidates}
                value={to_string(candidate.id)}
                selected={to_string(candidate.id) == to_string(@network_parent_id)}
              >
                Through {candidate.app_template.name}{netns_donor_label_suffix(candidate)}
              </option>
            </select>
          </.setting_row>
          <div :if={@network_parent_id not in [nil, ""]} class="px-6 pb-4">
            <.notice
              id="wizard-netns-shared"
              tone="warning"
              title="Every packet goes through that container, and nothing goes around it."
            >
              This one gets no ports, no network aliases and no address of its own; anything
              else sharing that network reaches it on <code class="hl-mono">localhost</code>,
              and Traefik reaches it via the other container. Host ports and host networking
              are not available.
            </.notice>
          </div>
          <div :if={plain_netns_donor?(@netns_candidates, @network_parent_id)} class="px-6 pb-4">
            <.notice id="wizard-netns-plain" tone="info" title="That container is not a VPN client">
              Its network is shared as-is and no kill-switch or firewall rules are derived for
              it. Sharing a namespace with an ordinary container is supported; it just does not
              tunnel anything.
            </.notice>
          </div>
        </.settings_group>
      </.form>

      <%!-- Access (single coherent choice: proxy XOR host ports XOR host network XOR internal) --%>
      <section id="wizard-access">
        <.section_heading title="Access" />
        <.item_list>
          <.access_option
            access="proxy"
            current={@access}
            icon="hero-globe-alt"
            title="Reverse proxy"
            desc="Served via Traefik at a domain"
          />
          <.access_option
            access="host"
            current={@access}
            icon="hero-server"
            title="Host ports"
            desc="Bind container ports to the host"
            disabled={@network_parent_id not in [nil, ""]}
            disabled_desc="No ports of its own to bind while routing through another container"
          />
          <.access_option
            access="host_network"
            current={@access}
            icon="hero-signal"
            title="Host network"
            desc="Share the host's network namespace"
            disabled={@network_parent_id not in [nil, ""]}
            disabled_desc="A container has one network namespace, and this one uses another container's"
          />
          <.access_option
            access="internal"
            current={@access}
            icon="hero-lock-closed"
            title="Internal only"
            desc="No external access"
          />
        </.item_list>
      </section>

      <.notice
        :if={@access == "host"}
        id="wizard-access-host-note"
        tone="warning"
        title="Container ports bind directly to the host"
      >
        Set which on the next step. Not reverse-proxied.
      </.notice>

      <.notice
        :if={@access == "host_network"}
        id="wizard-access-host-network-note"
        tone="warning"
        title="The container runs in the host's network namespace"
      >
        It listens on the host's ports directly, with nothing mapped. Pick this for apps that
        need broadcast or multicast discovery (mDNS, SSDP, DHCP), which a published port cannot
        forward. It gives up network isolation from the host: no tenant network, no reverse
        proxy, and no container-to-container DNS.
      </.notice>

      <.notice
        :if={@access == "internal"}
        id="wizard-access-internal-note"
        tone="info"
        title="No host ports and no public route"
      >
        Reachable only on the container network.
      </.notice>

      <section :if={@access == "proxy"} id="wizard-auth">
        <.section_heading title="Authentication" />
        <.item_list>
          <.auth_option
            auth="public"
            current={@auth}
            icon="hero-globe-alt"
            title={auth_title("public")}
            desc="Anyone with the domain"
          />
          <.auth_option
            auth="sso_protected"
            current={@auth}
            icon="hero-shield-check"
            title={auth_title("sso_protected")}
            desc="Requires login"
            refusal={sso_refusal(assigns)}
          />
          <.auth_option
            auth="private"
            current={@auth}
            icon="hero-lock-closed"
            title={auth_title("private")}
            desc="IP allowlist"
          />
        </.item_list>
      </section>
    </div>
    """
  end

  defp netns_help([], _parent_id),
    do:
      "Nothing in this space can share its network yet. Deploy a VPN client such as Gluetun first."

  defp netns_help(_candidates, parent_id) when parent_id in [nil, ""],
    do:
      "Route all of this container's traffic through another container — how an app is put " <>
        "behind a VPN client. Entries marked VPN client derive their own firewall rules from " <>
        "whatever is behind them."

  defp netns_help(_candidates, _parent_id), do: nil

  # `disabled` rather than hidden: a row that vanishes reads as a missing feature, where a
  # greyed one with a reason reads as a consequence of the choice above it.
  attr :access, :string, required: true
  attr :current, :string, required: true
  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :desc, :string, required: true
  attr :disabled, :boolean, default: false
  attr :disabled_desc, :string, default: nil

  defp access_option(assigns) do
    ~H"""
    <.list_item
      id={"wizard-access-#{@access}"}
      tone="subtle"
      status={@title}
      status_icon={@icon}
    >
      <:title>{@title}</:title>
      <:sub>{if(@disabled and @disabled_desc, do: @disabled_desc, else: @desc)}</:sub>
      <:actions>
        <div class="flex w-24 flex-none justify-end">
          <%= if @current == @access and not @disabled do %>
            <.selected_mark />
          <% else %>
            <button
              type="button"
              phx-click="update_access"
              phx-value-access={@access}
              disabled={@disabled}
              class="hl-btn hl-btn-sm hl-btn-secondary"
            >
              Choose
            </button>
          <% end %>
        </div>
      </:actions>
    </.list_item>
    """
  end

  attr :auth, :string, required: true
  attr :current, :string, required: true
  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :desc, :string, required: true
  attr :refusal, :string, default: nil, doc: "why it can't be chosen"

  defp auth_option(assigns) do
    ~H"""
    <.list_item id={"wizard-auth-#{@auth}"} tone="subtle" status={@title} status_icon={@icon}>
      <:title>{@title}</:title>
      <:sub>{@refusal || @desc}</:sub>
      <:actions>
        <div class="flex w-24 flex-none justify-end">
          <%= if @current == @auth do %>
            <.selected_mark />
          <% else %>
            <button
              type="button"
              phx-click="update_auth"
              phx-value-auth={@auth}
              disabled={@refusal != nil}
              class="hl-btn hl-btn-sm hl-btn-secondary"
            >
              Choose
            </button>
          <% end %>
        </div>
      </:actions>
    </.list_item>
    """
  end

  # ============================================================
  # Step 5: Review & Deploy
  # ============================================================

  # Its own form, not nested in the deploy form — nested forms are invalid HTML and the
  # browser drops the inner one's fields. Writes to assigns, which `advanced_attrs/1`
  # reads at deploy time, so both review layouts get the same behaviour for free.
  attr :memory_mb, :string, required: true
  attr :cpu_shares, :string, required: true
  attr :routed_port, :string, required: true
  attr :restart_policy, :string, required: true
  attr :sticky, :boolean, required: true
  attr :backend_scheme, :string, required: true
  attr :capabilities_add, :string, required: true
  attr :devices, :string, required: true
  attr :sysctls, :string, required: true

  defp advanced_panel(assigns) do
    ~H"""
    <.form
      for={to_form(%{}, as: :advanced)}
      id="advanced-form"
      phx-change="advanced_changed"
      class="hl-settings"
    >
      <.settings_group
        id="wizard-advanced"
        title="Advanced"
        description="Optional — all of these are editable later"
      >
        <.setting_row label="Memory limit (MB)">
          <input
            type="number"
            min="1"
            name="advanced[memory_mb]"
            value={@memory_mb}
            placeholder="Unlimited"
            aria-label="Memory limit in MB"
            class="hl-input"
          />
        </.setting_row>
        <.setting_row label="CPU shares">
          <input
            type="number"
            min="1"
            name="advanced[cpu_shares]"
            value={@cpu_shares}
            placeholder="Unlimited"
            aria-label="CPU shares"
            class="hl-input"
          />
        </.setting_row>
        <.setting_row
          label="Routed port"
          help="Which container port the proxy forwards to, for an app serving more than one."
        >
          <input
            type="number"
            min="1"
            max="65535"
            name="advanced[routed_port]"
            value={@routed_port}
            placeholder="Detected automatically"
            aria-label="Routed port"
            class="hl-input"
          />
        </.setting_row>
        <.setting_row label="Restart policy">
          <select name="advanced[restart_policy]" aria-label="Restart policy" class="hl-input">
            <option
              :for={
                {value, label} <- [
                  {"on-failure", "On failure (up to 3 times)"},
                  {"always", "Always"},
                  {"unless-stopped", "Unless stopped"},
                  {"no", "Never"}
                ]
              }
              value={value}
              selected={@restart_policy == value}
            >
              {label}
            </option>
          </select>
        </.setting_row>
        <.setting_row
          label="Backend protocol"
          help="How Traefik reaches the container, not how browsers reach the app. Pick HTTPS for an app that terminates TLS itself — code-server, a Unifi controller, anything run with --cert — which answers a plaintext request with 400."
        >
          <select name="advanced[backend_scheme]" aria-label="Backend protocol" class="hl-input">
            <option value="http" selected={@backend_scheme != "https"}>
              HTTP, the proxy terminates TLS
            </option>
            <option value="https" selected={@backend_scheme == "https"}>
              HTTPS, the container serves TLS itself
            </option>
          </select>
        </.setting_row>
        <.setting_row label="Sticky sessions" help="Pin each visitor to one replica.">
          <.form_switch name="advanced[sticky]" checked={@sticky} label="Sticky sessions" />
        </.setting_row>
      </.settings_group>

      <.settings_group
        id="wizard-kernel"
        title="Kernel privileges"
        description="Needed by VPN clients, USB/serial coordinators and anything managing its own network stack. Free text here; the deployment's Runtime card gives each of these a proper editor once it exists."
      >
        <.setting_row label="Capabilities added" help="One per line. The CAP_ prefix is optional.">
          <textarea
            name="advanced[capabilities_add]"
            rows="2"
            placeholder="NET_ADMIN"
            aria-label="Capabilities added"
            class="hl-input hl-mono h-auto py-2"
          >{@capabilities_add}</textarea>
        </.setting_row>
        <.setting_row label="Devices" help="One per line, host[:container[:rwm]].">
          <textarea
            name="advanced[devices]"
            rows="2"
            placeholder="/dev/net/tun"
            aria-label="Devices"
            class="hl-input hl-mono h-auto py-2"
          >{@devices}</textarea>
        </.setting_row>
        <.setting_row
          label="Sysctls"
          help="One key=value per line. Only net.*, fs.mqueue.* and the kernel IPC limits."
        >
          <textarea
            name="advanced[sysctls]"
            rows="2"
            placeholder="net.ipv4.conf.all.src_valid_mark=1"
            aria-label="Sysctls"
            class="hl-input hl-mono h-auto py-2"
          >{@sysctls}</textarea>
        </.setting_row>
      </.settings_group>
    </.form>
    """
  end

  defp step_review(assigns) do
    template = assigns.selected_template

    tenant =
      Enum.find(assigns.tenants, fn t -> to_string(t.id) == to_string(assigns.tenant_id) end)

    topo = Topology.from_wizard_state(assigns)

    assigns =
      assign(assigns, :tenant, tenant) |> assign(:template, template) |> assign(:topo, topo)

    ~H"""
    <div id="wizard-step-review" class="hl-settings">
      <.form
        for={to_form(%{})}
        id="deploy-review-form"
        phx-submit={if(@deploy_type == "compose", do: "deploy_compose", else: "deploy")}
        class="hl-settings"
      >
        <input type="hidden" name="tenant_id" value={@tenant_id || ""} />
        <input type="hidden" name="domain" value={@domain} />
        <input type="hidden" name="exposure_mode" value={@exposure_mode} />

        <%= for {port, idx} <- Enum.with_index(@ports) do %>
          <input type="hidden" name={"ports[#{idx}][internal]"} value={port["internal"]} />
          <input
            type="hidden"
            name={"ports[#{idx}][external]"}
            value={port["external"] || port["internal"]}
          />
          <input type="hidden" name={"ports[#{idx}][role]"} value={port["role"] || "other"} />
          <input
            type="hidden"
            name={"ports[#{idx}][protocol]"}
            value={Access.port_protocol(port)}
          />
          <input
            type="hidden"
            name={"ports[#{idx}][description]"}
            value={port["description"] || ""}
          />
          <input
            type="hidden"
            name={"ports[#{idx}][optional]"}
            value={to_string(port["optional"] || false)}
          />
          <input
            type="hidden"
            name={"ports[#{idx}][published]"}
            value={to_string(port["published"] || false)}
          />
        <% end %>

        <%= for {vol, idx} <- Enum.with_index(@volumes) do %>
          <input
            type="hidden"
            name={"volumes[#{idx}][container_path]"}
            value={vol["path"] || vol["container_path"] || ""}
          />
          <%!-- type/source must ride along. Deploy is submitted from THIS form, so
                      a folder mount configured on the previous step died right here: the
                      hidden inputs rebuilt it from container_path alone and SpecBuilder
                      then minted an empty named volume in its place. --%>
          <input type="hidden" name={"volumes[#{idx}][type]"} value={vol["type"] || ""} />
          <input
            type="hidden"
            name={"volumes[#{idx}][source]"}
            value={vol["source"] || ""}
          />
          <input
            type="hidden"
            name={"volumes[#{idx}][description]"}
            value={vol["description"] || ""}
          />
          <input
            type="hidden"
            name={"volumes[#{idx}][optional]"}
            value={to_string(vol["optional"] || false)}
          />
          <%!-- Rides along for the same reason type/source do: deploy is submitted
                      from THIS form, so a mount the operator marked read-only one step
                      earlier came up writable. --%>
          <input
            type="hidden"
            name={"volumes[#{idx}][read_only]"}
            value={to_string(vol["read_only"] in [true, "true"])}
          />
          <input
            type="hidden"
            name={"volumes[#{idx}][borrowed]"}
            value={to_string(vol["borrowed"] == true)}
          />
        <% end %>

        <section :if={@topo.nodes != []} id="wizard-topology">
          <.section_heading title="Topology" />
          <.topology nodes={@topo.nodes} edges={@topo.edges} />
        </section>

        <div id="wizard-review-summary" class="hl-grid">
          <.kv_card id="wizard-review-app" title="Application" icon="hero-cube">
            <.kv_row icon="hero-cube" label="Name">
              <%= if @template do %>
                {@template.name}
              <% else %>
                {count_label(length(@compose_services), "service")}
              <% end %>
            </.kv_row>
            <.kv_row :if={effective_image(@template, @image_override)} icon="hero-cube" label="Image">
              <span class="hl-mono">{effective_image(@template, @image_override)}</span>
            </.kv_row>
            <.kv_row icon="hero-folder" label="Space">
              {if(@tenant, do: @tenant.name, else: "Not selected")}
            </.kv_row>
          </.kv_card>
          <.kv_card
            id="wizard-review-network"
            title="Network"
            icon="hero-globe-alt"
            aside={access_title(@access)}
          >
            <.kv_row icon="hero-globe-alt" label="Domain">
              <%= if @domain != "" do %>
                <span class="hl-mono">{@domain}</span>
              <% else %>
                None
              <% end %>
            </.kv_row>
            <.kv_row :if={@access == "proxy"} icon="hero-lock-closed" label="Access">
              {auth_title(@auth)}
            </.kv_row>
          </.kv_card>
          <.kv_card
            id="wizard-review-data"
            title="Data"
            icon="hero-circle-stack"
            aside={count_label(length(@volumes), "volume")}
          >
            <.kv_row id="wizard-review-ports" icon="hero-arrows-right-left" label="Ports">
              {if(@ports == [], do: "None", else: port_summary(@ports))}
            </.kv_row>
            <.kv_row
              :for={{vol, idx} <- Enum.with_index(@volumes)}
              id={"wizard-review-volume-#{idx}"}
              icon="hero-archive-box"
              label={vol["path"] || vol["container_path"] || ""}
            >
              <span class="hl-mono">
                {review_volume_source(vol, @tenant, @template, @compose_services)}
              </span>
              <span :if={vol["read_only"] in [true, "true"]} class="hl-subtle">· read-only</span>
            </.kv_row>
          </.kv_card>
        </div>

        <section id="wizard-review-env">
          <.section_heading title="Environment variables">
            <:actions><span class="hl-subtle">{env_count_label(@env_vars)}</span></:actions>
          </.section_heading>
          <p :if={@env_vars == []} id="wizard-review-env-empty" class="hl-subtle">
            No environment variables
          </p>
          <.table_well
            :if={@env_vars != []}
            id="wizard-review-env-rows"
            rows={Enum.with_index(@env_vars)}
            row_id={fn {_env, idx} -> "wizard-review-env-#{idx}" end}
          >
            <:col :let={{env, _idx}} label="Variable" mono>{env["key"]}</:col>
            <:col :let={{env, idx}} label="Value">
              <div class="hl-row flex-nowrap">
                <span class="hl-mono">
                  {if(env_shown?(env, idx, @revealed_env),
                    do: env["value"] || "",
                    else: Homelab.SecretKeys.mask()
                  )}
                </span>
                <%!-- This is the last screen before the value is written into a container,
                     and it is the one an operator reads to check that the password the
                     wizard generated is the password the database is about to get. --%>
                <button
                  :if={env_secret?(env)}
                  type="button"
                  phx-click="toggle_env_visibility"
                  phx-value-secret={idx}
                  aria-pressed={to_string(env_shown?(env, idx, @revealed_env))}
                  aria-label={
                    if(env_shown?(env, idx, @revealed_env),
                      do: "Hide #{env["key"]}",
                      else: "Show #{env["key"]}"
                    )
                  }
                  class="hl-btn hl-btn-icon"
                >
                  <.icon
                    name={
                      if(env_shown?(env, idx, @revealed_env),
                        do: "hero-eye-slash",
                        else: "hero-eye"
                      )
                    }
                    class="hl-icon size-4"
                  />
                </button>
              </div>
            </:col>
          </.table_well>
        </section>

        <.notice
          :if={@exposure_mode == "host_network"}
          id="wizard-review-host-network"
          tone="warning"
          icon="hero-signal"
          title="Host network"
        >
          The container shares the host's network namespace. Every port it listens on is open on
          the host directly — no mapping, no tenant network, and no Traefik route.
        </.notice>
        <.notice
          :if={@exposure_mode == "service"}
          id="wizard-review-service"
          tone="info"
          icon="hero-server-stack"
          title="Service mode"
        >
          No host ports published. Traffic routed exclusively through Traefik.
        </.notice>
      </.form>

      <%!-- Outside the deploy form: nested forms are invalid HTML. --%>
      <.advanced_panel
        memory_mb={@adv_memory_mb}
        cpu_shares={@adv_cpu_shares}
        routed_port={@adv_routed_port}
        restart_policy={@adv_restart_policy}
        sticky={@adv_sticky}
        backend_scheme={@adv_backend_scheme}
        capabilities_add={@adv_capabilities_add}
        devices={@adv_devices}
        sysctls={@adv_sysctls}
      />
    </div>
    """
  end

  defp effective_image(nil, _image_override), do: nil
  defp effective_image(template, image_override), do: image_override || template.image

  defp access_title(access) do
    {^access, title, _desc} = List.keyfind(Access.access_choices(), access, 0)
    title
  end

  defp auth_title("public"), do: "None"
  defp auth_title("sso_protected"), do: "SSO"
  defp auth_title("private"), do: "LAN only"

  defp env_shown?(env, idx, revealed_env),
    do: not env_secret?(env) or MapSet.member?(revealed_env, idx)

  # A row that nobody marked is secret.
  defp env_secret?(env), do: Map.get(env, "secret", true)

  # "3000 (Web), 2222:22 (SSH)": the host side appears only for a published port. A role
  # outside the dropdown's list, which a template can carry, is shown as stored.
  defp port_summary(ports) do
    roles = Map.new(PortRoles.available_roles(), fn {label, value} -> {value, label} end)

    Enum.map_join(ports, ", ", fn port ->
      base =
        if port["published"] in [true, "true"],
          do: "#{port["external"] || port["internal"]}:#{port["internal"]}",
          else: to_string(port["internal"])

      base = if Access.udp?(port), do: base <> "/udp", else: base

      case port["role"] do
        role when role in [nil, "", "other"] -> base
        role -> "#{base} (#{Map.get(roles, role, role)})"
      end
    end)
  end

  defp review_volume_source(vol, tenant, template, compose_services) do
    case VolumeSpec.kind(vol) do
      "managed" -> managed_volume_name(vol, tenant, template, compose_services)
      _ -> vol["source"]
    end
  end

  # ============================================================
  # Visual Editor Panel
  # ============================================================

  defp visual_editor_panel(assigns) do
    topo = assigns |> Map.put(:sso_refusal, sso_refusal(assigns)) |> Topology.from_wizard_state()

    tenant =
      Enum.find(assigns.tenants, fn t -> to_string(t.id) == to_string(assigns.tenant_id) end)

    assigns = assign(assigns, topo: topo, tenant: tenant)

    ~H"""
    <div id="wizard-visual" class="hl-settings">
      <.topology_editor
        nodes={@topo.nodes}
        edges={@topo.edges}
        on_change="topology_change"
        on_add="topology_add"
        on_remove="topology_remove"
      />

      <div class="hl-grid">
        <.kv_card
          id="wizard-visual-space"
          title="Space"
          icon="hero-folder"
          aside="Switch to Form mode to change space"
        >
          <.kv_row icon="hero-folder" label="Space">
            {if(@tenant, do: @tenant.name, else: "Not selected")}
          </.kv_row>
        </.kv_card>
        <.kv_card id="wizard-visual-config" title="Configuration" icon="hero-adjustments-horizontal">
          <.kv_row icon="hero-arrows-right-left" label="Ports">{length(@ports)}</.kv_row>
          <.kv_row icon="hero-archive-box" label="Volumes">{length(@volumes)}</.kv_row>
          <.kv_row icon="hero-key" label="Env vars">{length(@env_vars)}</.kv_row>
        </.kv_card>
      </div>

      <.advanced_panel
        memory_mb={@adv_memory_mb}
        cpu_shares={@adv_cpu_shares}
        routed_port={@adv_routed_port}
        restart_policy={@adv_restart_policy}
        sticky={@adv_sticky}
        backend_scheme={@adv_backend_scheme}
        capabilities_add={@adv_capabilities_add}
        devices={@adv_devices}
        sysctls={@adv_sysctls}
      />

      <%!-- Submitted by the Deploy button in the footer, through its form attribute. --%>
      <.form
        for={to_form(%{})}
        id="visual-deploy-form"
        phx-submit={if(@deploy_type == "compose", do: "deploy_compose", else: "deploy")}
        class="hidden"
      >
        <input type="hidden" name="tenant_id" value={@tenant_id || ""} />
        <input type="hidden" name="domain" value={@domain} />
        <input type="hidden" name="exposure_mode" value={@exposure_mode} />
        <input
          :for={{port, idx} <- Enum.with_index(@ports)}
          type="hidden"
          name={"ports[#{idx}][internal]"}
          value={port["internal"]}
        />
        <input
          :for={{port, idx} <- Enum.with_index(@ports)}
          type="hidden"
          name={"ports[#{idx}][external]"}
          value={port["external"] || port["internal"]}
        />
        <input
          :for={{port, idx} <- Enum.with_index(@ports)}
          type="hidden"
          name={"ports[#{idx}][role]"}
          value={port["role"] || "other"}
        />
        <input
          :for={{port, idx} <- Enum.with_index(@ports)}
          type="hidden"
          name={"ports[#{idx}][protocol]"}
          value={Access.port_protocol(port)}
        />
        <input
          :for={{port, idx} <- Enum.with_index(@ports)}
          type="hidden"
          name={"ports[#{idx}][published]"}
          value={to_string(port["published"] || false)}
        />
        <input
          :for={{vol, idx} <- Enum.with_index(@volumes)}
          type="hidden"
          name={"volumes[#{idx}][container_path]"}
          value={vol["path"] || vol["container_path"] || ""}
        />
        <%!-- Same as the review form: without these, deploying from Visual mode
                  silently downgrades every folder mount to an empty named volume. --%>
        <input
          :for={{vol, idx} <- Enum.with_index(@volumes)}
          type="hidden"
          name={"volumes[#{idx}][type]"}
          value={vol["type"] || ""}
        />
        <input
          :for={{vol, idx} <- Enum.with_index(@volumes)}
          type="hidden"
          name={"volumes[#{idx}][source]"}
          value={vol["source"] || ""}
        />
        <input
          :for={{vol, idx} <- Enum.with_index(@volumes)}
          type="hidden"
          name={"volumes[#{idx}][read_only]"}
          value={to_string(vol["read_only"] in [true, "true"])}
        />
        <input
          :for={{vol, idx} <- Enum.with_index(@volumes)}
          type="hidden"
          name={"volumes[#{idx}][borrowed]"}
          value={to_string(vol["borrowed"] == true)}
        />
      </.form>
    </div>
    """
  end

  # ============================================================
  # Helpers
  # ============================================================

  defp prev_step("app"), do: "type"
  defp prev_step("network"), do: "app"
  defp prev_step("config"), do: "network"
  defp prev_step("review"), do: "config"
  defp prev_step(_), do: "type"

  defp build_step_params(socket, step) do
    params = %{"step" => step}

    params =
      if socket.assigns.deploy_type,
        do: Map.put(params, "type", socket.assigns.deploy_type),
        else: params

    params =
      if socket.assigns.selected_template && socket.assigns.selected_template.id,
        do: Map.put(params, "template_id", socket.assigns.selected_template.id),
        else: params

    params
  end

  defp build_env_var_list(template) do
    default_env = template.default_env || %{}
    required_env = template.required_env || []
    secret? = &Environment.secret_by_default?(template.env_schema, &1)

    required_items =
      Enum.map(required_env, fn key ->
        value = Map.get(default_env, key, "")
        %{"key" => key, "value" => value, "required" => true, "secret" => secret?.(key)}
      end)

    default_items =
      default_env
      |> Enum.reject(fn {key, _} -> key in required_env end)
      |> Enum.map(fn {key, value} ->
        %{"key" => key, "value" => value, "required" => false, "secret" => secret?.(key)}
      end)

    required_items ++ default_items
  end

  # The rows as the `env` of a deployment. A variable left blank is not set.
  defp env_attrs(rows) do
    for %{"key" => key, "value" => value} = row <- rows,
        not blank?(key),
        value not in [nil, ""],
        into: %{},
        do: {String.trim(key), %{"value" => value, "secret" => env_secret?(row)}}
  end

  defp merge_template_with_enrichment(template, enriched_entry) do
    existing_default_env = template.default_env || %{}
    existing_required_env = template.required_env || []

    merged_default_env = Map.merge(enriched_entry.default_env, existing_default_env)

    all_known_keys = MapSet.new(Map.keys(existing_default_env) ++ existing_required_env)
    new_required = Enum.reject(enriched_entry.required_env, &MapSet.member?(all_known_keys, &1))
    merged_required_env = existing_required_env ++ new_required

    existing_ports = template.ports || []

    enriched_ports =
      Enum.map(enriched_entry.required_ports, fn port ->
        %{
          "internal" => port["internal"],
          "external" => port["external"],
          "description" => port["description"],
          "role" => port["role"] || "other",
          "optional" => port["optional"] || false,
          "published" => port["published"] || false
        }
      end)

    existing_port_internals = MapSet.new(existing_ports, fn p -> p["internal"] end)

    new_ports =
      Enum.reject(enriched_ports, fn p ->
        MapSet.member?(existing_port_internals, p["internal"])
      end)

    existing_vols = template.volumes || []

    enriched_vols =
      Enum.map(enriched_entry.required_volumes, fn v ->
        %{"container_path" => v["path"] || v["container_path"], "description" => v["description"]}
      end)

    existing_vol_paths = MapSet.new(existing_vols, fn v -> v["container_path"] end)

    new_vols =
      Enum.reject(enriched_vols, fn v ->
        MapSet.member?(existing_vol_paths, v["container_path"])
      end)

    struct(template, %{
      default_env: merged_default_env,
      required_env: merged_required_env,
      ports: existing_ports ++ new_ports,
      volumes: existing_vols ++ new_vols
    })
  end

  attr :stage, :string, required: true
  attr :affects, :string, required: true
  defp section_enrichment_badge(%{stage: nil} = assigns), do: ~H""

  defp section_enrichment_badge(assigns) do
    active? = stage_affects?(assigns.stage, assigns.affects)
    done? = stage_past?(assigns.stage, assigns.affects)
    assigns = assign(assigns, active?: active?, done?: done?)

    ~H"""
    <span :if={@active?} class="hl-row text-xs font-medium text-info-text">
      <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-3.5" /></span>
      <%= cond do %>
        <% @affects == "inspecting" -> %>
          Scanning image...
        <% @affects == "scanning" -> %>
          Scanning repo...
        <% true -> %>
          Loading...
      <% end %>
    </span>
    <span :if={@done? && !@active?} class="hl-row text-xs font-medium text-success-text">
      <.icon name="hero-check" class="hl-icon size-3.5" /> Discovered
    </span>
    """
  end

  attr :count, :integer, default: 3

  defp skeleton_rows(assigns) do
    ~H"""
    <div class="hl-table-well animate-pulse" aria-hidden="true">
      <div :for={_ <- 1..@count} class="flex gap-3 border-b border-line p-4 last:border-b-0">
        <div class="h-8 flex-1 rounded-md bg-base-200"></div>
        <div class="h-8 flex-1 rounded-md bg-base-200"></div>
        <div class="h-8 w-24 rounded-md bg-base-200"></div>
      </div>
    </div>
    """
  end

  @enrichment_stage_order ~w(inspecting scanning merging)
  defp stage_affects?(current, target), do: current == target

  defp stage_past?(current, target) do
    current_idx = Enum.find_index(@enrichment_stage_order, &(&1 == current)) || -1
    target_idx = Enum.find_index(@enrichment_stage_order, &(&1 == target)) || 99
    current_idx > target_idx
  end

  defp recompute_suggestions(socket) do
    env_vars = socket.assigns.env_vars
    domain = socket.assigns[:domain] || ""
    companion_names = Enum.map(socket.assigns.compose_services, fn svc -> svc[:name] end)

    db_suggestions =
      DatabaseDetector.detect(env_vars)
      |> Enum.map(fn suggestion ->
        companion_slug = "#{suggestion.db_type}-companion"
        Map.put(suggestion, :resolved?, companion_slug in companion_names)
      end)

    socket
    |> assign(:db_suggestions, db_suggestions)
    |> assign(
      :infra_suggestions,
      InfraDetector.detect(env_vars,
        domain: domain,
        oidc_discovery: socket.assigns.oidc_discovery
      )
    )
  end

  defp non_blank(""), do: nil
  defp non_blank(nil), do: nil
  defp non_blank(val), do: val

  # What the operator picked, which SSO can refuse. A template's own access is not picked:
  # the wizard opens on it, and the deploy is what refuses it.
  defp choose_exposure(socket, "sso_protected") do
    case sso_refusal(socket.assigns) do
      nil -> assign_exposure(socket, "sso_protected")
      why -> put_flash(socket, :error, why)
    end
  end

  defp choose_exposure(socket, exposure), do: assign_exposure(socket, exposure)

  defp sso_refusal(%{domain_preview: hosts, additional_domains: others}),
    do: SignInProvider.sso_refusal(hosts ++ Enum.map(others, & &1["host"]))

  # Derive access + auth from the canonical exposure_mode (keeps the three in sync
  # whichever path sets it: the Access buttons, update_network, or topology_change).
  defp assign_exposure(socket, exposure) when is_binary(exposure) and exposure != "" do
    socket
    |> assign(:exposure_mode, exposure)
    |> assign(:access, Access.access_of(exposure))
    |> assign(:auth, Access.auth_of(exposure))
  end

  defp assign_exposure(socket, _), do: socket

  # A template's exposure_mode is the app's default access (`Access.effective_exposure/1`
  # falls back to it), so the wizard opens on it rather than on a fixed choice.
  defp assign_template_exposure(socket, template),
    do: assign_exposure(socket, to_string(template.exposure_mode))

  # config_changed sync: merge the indexed form params back into the existing
  # rows, preserving fields the form doesn't render (descriptions, roles, etc.).
  # Whether this port is the one Traefik will forward to on an app whose proxy carries an
  # access check -- SSO's forwardAuth or private's ip allowlist. Middleware runs on the
  # ROUTE, so binding that port to the host would publish the app with the check skipped,
  # and `SpecBuilder.build_ports/1` drops it. Greying the box out here is the same rule
  # said before the deploy instead of after it.
  #
  # `:public` is proxied but guards nothing, so it is not included -- publishing its
  # routed port is a plain "also answer on the LAN", which is the operator's call.
  defp wizard_guarded_port?(port, adv_routed_port, exposure_mode, ports) do
    exposure_mode in ~w(sso_protected private) and
      to_string(port["internal"]) == wizard_routed_port(adv_routed_port, ports)
  end

  # An explicit pick in Advanced is a DECISION and wins, exactly as it does in
  # `SpecBuilder.routed_port/1`; with no pick, the guess is delegated rather than copied
  # so the port this greys out is always the port that actually gets routed.
  defp wizard_routed_port(adv, _ports) when is_binary(adv) and adv != "", do: String.trim(adv)
  defp wizard_routed_port(_adv, ports), do: SpecBuilder.guess_port(ports)

  defp sync_ports(params, existing) do
    merge_indexed(existing, params, fn row, p ->
      row
      |> put_present(p, "internal")
      |> put_present(p, "external")
      |> put_present(p, "role")
      |> put_present(p, "protocol")
      |> Map.put("published", p["published"] == "true")
    end)
  end

  # `type` and `source` ride along, or switching a row to Folder and typing its host path
  # would be discarded the moment the operator added or removed another row.
  # `kind` is merged in and then resolved, so the row's `type`/`source` follow the choice
  # the operator just made — and the kind itself is KEPT on the row, because the one
  # state it expresses that `type`/`source` cannot is a row switched to shared whose
  # volume is not picked yet. Dropping it would snap the select back to Managed on the
  # very change event that opened the dropdown.
  defp sync_volumes(params, existing) do
    merge_indexed(existing, params, fn row, p ->
      row
      |> put_present(p, "container_path")
      |> put_present(p, "kind")
      |> put_present(p, "type")
      |> put_present(p, "source")
      |> put_present(p, "read_only")
      |> put_present(p, "borrowed")
      |> VolumeSpec.apply_kind()
    end)
  end

  defp sync_env(params, existing) do
    merge_indexed(existing, params, fn row, p ->
      row = put_present(row, p, "key")
      if p["value"], do: Map.update!(row, "value", &OneLineInput.typed(&1, p["value"])), else: row
    end)
  end

  # What the operator typed WINS over what discovery found. A discovered key they have
  # not touched is added; a discovered key they HAVE filled in keeps their value. A key
  # they added themselves is never dropped just because the image did not mention it.
  defp merge_env_vars(existing, discovered) do
    typed = MapSet.new(existing, & &1["key"])

    new_keys = Enum.reject(discovered, &MapSet.member?(typed, &1["key"]))

    # Carry `required` forward from discovery so a newly-known required var still
    # announces itself, without touching the value.
    required = MapSet.new(discovered, & &1["key"])

    existing
    |> Enum.map(fn env ->
      if MapSet.member?(required, env["key"]) do
        found = Enum.find(discovered, &(&1["key"] == env["key"]))
        Map.put(env, "required", found["required"] || env["required"] || false)
      else
        env
      end
    end)
    |> Kernel.++(new_keys)
  end

  defp merge_indexed(existing, params, fun) when is_map(params) and is_list(existing) do
    existing
    |> Enum.with_index()
    |> Enum.map(fn {row, idx} ->
      case params[to_string(idx)] do
        nil -> row
        p -> fun.(row, p)
      end
    end)
  end

  defp merge_indexed(existing, _params, _fun), do: existing

  defp put_present(row, params, key) do
    case Map.fetch(params, key) do
      {:ok, value} -> Map.put(row, key, value)
      :error -> row
    end
  end

  # Which of the variables an app and its database share is the password.
  defp sensitive_key?(key), do: Homelab.SecretKeys.sensitive?(key)

  defp image_display_name(image) do
    image
    |> String.split("/")
    |> List.last()
    |> String.split(":")
    |> List.first()
  end

  # `:domain` is the raw field and `:domain_preview` is what `domain_attrs/1` would make
  # of it, kept together so they cannot disagree. The preview is derived rather than
  # stored because it is a READING of the field -- the moment it were assigned anywhere
  # separately it would be one edit behind, which for a field whose whole purpose is now
  # to show that it split correctly is worse than not showing it.
  defp put_domain(socket, value) do
    socket
    |> assign(:domain, value)
    |> assign(:domain_preview, Hostname.split(value))
  end

  # The domain field is ONE input that may name several hosts, so this is where "what
  # the operator typed" becomes "what the schema stores": the first hostname is the
  # deployment's `domain`, every other one an entry in `additional_domains` reaching the
  # same container on the same port.
  #
  # Splitting here rather than rejecting is the whole point. An operator standing up a
  # Matrix homeserver has two names -- `communication.ventures` and
  # `matrix.communication.ventures` -- and one box to put them in, and comma-separating
  # them is the obvious move. Before this, that value was stored whole and emitted whole:
  # one Traefik router with an unbuildable rule, one ACME order Let's Encrypt refused,
  # and an app reachable at neither name. The comma was never the mistake; the single
  # input was.
  #
  # Aliases are created bare -- no `path_prefix`, no `port` -- because that is the only
  # reading of a plain list of names: all of them, whole, to this app. Scoping one to a
  # path (Synapse's `/.well-known/matrix` delegation) is a deliberate act and belongs to
  # the Additional domains editor in deployment settings, which can express it.
  defp domain_attrs(value) do
    case Hostname.split_primary(value) do
      {nil, _aliases} ->
        %{domain: nil, additional_domains: []}

      {primary, aliases} ->
        %{
          domain: primary,
          additional_domains:
            Enum.map(aliases, &%{"host" => &1, "path_prefix" => nil, "port" => nil})
        }
    end
  end

  # Only the fields the operator actually filled in. A blank stays absent rather than
  # becoming an explicit override, so an untouched Advanced panel leaves the deployment
  # inheriting from its template exactly as before.
  # A template's suggested additional-domain maps, turned into editable form rows. Host is
  # kept as-is (blank from a template suggestion) and filled from the domain later.
  defp editable_suggested_domains(suggested) do
    suggested
    |> List.wrap()
    |> Enum.map(fn entry ->
      %{
        "host" => entry["host"] || "",
        "path_prefix" => entry["path_prefix"] || "",
        "port" => to_string(entry["port"] || "")
      }
    end)
  end

  # The network form posts its domain rows as an indexed map; parse them back to a list.
  # A change that carries no `domains` key (nothing rendered yet) keeps the existing rows
  # rather than wiping them.
  defp sync_wizard_domains(params, _fallback) when is_map(params) do
    params
    |> Enum.sort_by(fn {idx, _row} -> String.to_integer(idx) end)
    |> Enum.map(fn {_idx, row} ->
      %{
        "host" => row["host"] || "",
        "path_prefix" => row["path_prefix"] || "",
        "port" => row["port"] || ""
      }
    end)
  end

  defp sync_wizard_domains(_params, fallback), do: fallback

  # Fill a still-blank host with the parent of the primary domain (matrix.example.com ->
  # example.com), so a template suggestion becomes concrete once the operator names their
  # domain. A host they typed is non-blank and left alone.
  #
  # Taken from the PRIMARY host, not the raw field, because that field may name several
  # (`Hostname.split_primary/1`). `parent_domain/1` on the whole of
  # `matrix.example.com, chat.example.com` returns `example.com, chat.example.com` -- not
  # a hostname, which the alias validation then rejects with an error pointing at a row the
  # operator never typed and cannot see is wrong.
  defp fill_suggested_hosts(rows, domain) do
    {primary, _aliases} = Hostname.split_primary(domain)

    case Catalog.parent_domain(primary) do
      nil -> rows
      apex -> Enum.map(rows, &fill_blank_host(&1, apex))
    end
  end

  defp fill_blank_host(row, apex) do
    if String.trim(row["host"] || "") == "", do: Map.put(row, "host", apex), else: row
  end

  # Additional hostnames are proxy-only, same as the primary domain -- host/internal access
  # never gets a route. A blank-host row is dropped rather than saved as an unroutable rule.
  #
  # The domain FIELD and this editor both name extra hostnames, and both are the operator's
  # input, so they COMBINE rather than replace. Merging the editor's list over the field's
  # -- which is what a plain `Map.merge` of the two did -- silently dropped every alias
  # typed into the domain box the moment a template seeded a row: deploy Synapse under
  # `matrix.example.com, chat.example.com` and `chat.example.com` never reached Traefik,
  # with no error, nothing in the logs, and the row still on screen.
  #
  # Deduped on {host, path_prefix} because that PAIR, not the host alone, is what makes a
  # distinct router -- the same line `Deployment.duplicates_primary?/2` draws when it calls
  # a path-scoped duplicate "a genuinely distinct router". An editor row wins a true tie,
  # being the only one of the two that can carry a `port`.
  #
  # The dedupe lives here because this is the only place the two lists meet:
  # `validate_additional_domains/1` checks entries but does not dedupe them, so a blind
  # `++` would have shipped two identical routers unchallenged.
  defp merge_wizard_domains(attrs, socket, "proxy") do
    from_editor = parse_wizard_domains(socket.assigns.additional_domains)
    editor_keys = MapSet.new(from_editor, &domain_key/1)

    from_field =
      attrs
      |> Map.get(:additional_domains, [])
      |> Enum.reject(&MapSet.member?(editor_keys, domain_key(&1)))

    Map.put(attrs, :additional_domains, from_field ++ from_editor)
  end

  defp merge_wizard_domains(attrs, _socket, _access), do: attrs

  # Through `Hostname.normalize/1` so the two sources are compared as they will be STORED:
  # the changeset normalizes both lists on the way in, so `Matrix.Example.COM` typed in one
  # place has to collide with `matrix.example.com` seeded in the other.
  defp domain_key(entry) do
    {Hostname.normalize(entry["host"]), non_blank(entry["path_prefix"])}
  end

  defp parse_wizard_domains(rows) do
    rows
    |> List.wrap()
    |> Enum.reject(fn row -> String.trim(row["host"] || "") == "" end)
    |> Enum.map(fn row ->
      %{
        "host" => String.trim(row["host"]),
        "path_prefix" => non_blank(String.trim(row["path_prefix"] || "")),
        "port" => parse_int(row["port"])
      }
    end)
  end

  defp advanced_attrs(socket) do
    limits =
      %{}
      |> put_number("memory_mb", socket.assigns.adv_memory_mb)
      |> put_number("cpu_shares", socket.assigns.adv_cpu_shares)

    %{}
    |> put_if(:resource_limits_override, if(limits == %{}, do: nil, else: limits))
    |> put_if(:routed_port, parse_int(socket.assigns.adv_routed_port))
    |> put_if(
      :restart_policy_override,
      Access.restart_policy_override(socket.assigns.adv_restart_policy)
    )
    |> put_if(:proxy_options, wizard_proxy_options(socket.assigns))
    # Left absent when blank rather than stored as [], so the template still wins —
    # same rule the rest of this function follows. An operator who wants to CLEAR what
    # the template grants does it on the Runtime card, which can express [].
    |> put_if(
      :capabilities_add_override,
      blank_to_nil_list(RuntimeSpec.parse_capabilities(socket.assigns.adv_capabilities_add))
    )
    |> put_if(
      :devices_override,
      blank_to_nil_list(parse_device_lines(socket.assigns.adv_devices))
    )
    |> put_if(:sysctls_override, blank_to_nil_map(parse_sysctl_lines(socket.assigns.adv_sysctls)))
  end

  # `nil` when neither option was touched, so `put_if/3` leaves `proxy_options` out
  # entirely and the deployment keeps the schema default — the shape this had when sticky
  # was the only option. Writing `%{"backend_scheme" => "http"}` unconditionally would
  # instead make every wizard deploy carry a proxy_options map saying nothing.
  defp wizard_proxy_options(%{adv_sticky: false, adv_backend_scheme: scheme})
       when scheme != "https",
       do: nil

  defp wizard_proxy_options(assigns) do
    %{"sticky" => assigns.adv_sticky, "backend_scheme" => assigns.adv_backend_scheme}
  end

  # `/dev/net/tun` or `/dev/sda:/dev/xvda:rw`, one per line — the compose spelling, so
  # an operator can paste a line straight out of the file they are replacing.
  defp parse_device_lines(text) do
    (text || "")
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> RuntimeSpec.parse_devices()
  end

  defp parse_sysctl_lines(text) do
    (text || "")
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> RuntimeSpec.parse_sysctls()
  end

  defp blank_to_nil_map(map) when map_size(map) == 0, do: nil
  defp blank_to_nil_map(map), do: map

  # Deployments in the chosen space that could host this container's network namespace.
  # Excludes anything already inside another namespace (chains are not supported) and
  # host-networked containers (which have no namespace of their own to share).
  defp assign_netns_candidates(socket) do
    candidates =
      case socket.assigns.tenant_id do
        nil ->
          []

        "" ->
          []

        tenant_id ->
          tenant_id
          |> to_string()
          |> String.to_integer()
          |> Homelab.Deployments.list_deployments_for_tenant()
          |> Enum.filter(fn candidate ->
            is_nil(candidate.network_parent_id) and not Access.host_network_mode?(candidate)
          end)
          # VPN clients first: every other container in the space is a legitimate but
          # much rarer choice, and the list gives no other clue which is which.
          |> Enum.sort_by(&{netns_donor_rank(&1), &1.app_template.name})
      end

    socket
    |> assign(:netns_candidates, candidates)
    # A donor selected and then made ineligible (space changed, container removed) must
    # not survive as an id pointing at nothing.
    |> then(fn socket ->
      if socket.assigns.network_parent_id in [nil, ""] or
           Enum.any?(
             candidates,
             &(to_string(&1.id) == to_string(socket.assigns.network_parent_id))
           ) do
        socket
      else
        assign(socket, :network_parent_id, nil)
      end
    end)
  end

  defp reset_access_if_netns(socket) do
    if netns_forbidden_access?(socket.assigns.network_parent_id, socket.assigns.access) do
      socket
      |> assign(:access, "proxy")
      |> assign(:exposure_mode, Access.exposure_for("proxy", socket.assigns.auth))
    else
      socket
    end
  end

  defp netns_forbidden_access?(parent_id, access) when parent_id not in [nil, ""],
    do: access in ["host", "host_network"]

  defp netns_forbidden_access?(_parent_id, _access), do: false

  defp netns_donor_rank(%{app_template: %{netns_donor_kind: kind}}) when is_binary(kind), do: 0
  defp netns_donor_rank(_candidate), do: 1

  defp netns_donor_label_suffix(%{app_template: %{netns_donor_kind: kind}}) when is_binary(kind),
    do: " — VPN client"

  defp netns_donor_label_suffix(_candidate), do: ""

  # True when a donor is selected and it derives no firewall rules of its own.
  defp plain_netns_donor?(_candidates, parent_id) when parent_id in [nil, ""], do: false

  defp plain_netns_donor?(candidates, parent_id) do
    case Enum.find(candidates, &(to_string(&1.id) == to_string(parent_id))) do
      nil -> false
      candidate -> netns_donor_rank(candidate) == 1
    end
  end

  # A namespace donor being given a hostname of its own.
  defp netns_donor_domain?(%{netns_donor_kind: kind}, domain)
       when is_binary(kind) and is_binary(domain),
       do: String.trim(domain) != ""

  defp netns_donor_domain?(_template, _domain), do: false

  defp netns_attrs(socket) do
    case socket.assigns.network_parent_id do
      id when id in [nil, ""] -> %{}
      id -> %{network_parent_id: to_string(id) |> String.to_integer()}
    end
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp put_number(map, key, value) do
    case parse_int(value) do
      nil -> map
      number -> Map.put(map, key, number)
    end
  end

  defp parse_int(value) do
    case Integer.parse(to_string(value)) do
      {number, _rest} when number > 0 -> number
      _ -> nil
    end
  end

  # A compose service whose name collides with an existing template used to REWRITE that
  # template — image, ports, volumes and env — and templates are shared by slug. So
  # importing a stack into one space silently changed what every other space's deployment
  # of that slug runs, on its next redeploy. Deploying app X in space B changed app X in
  # space A, with nothing said about it.
  #
  # Reuse an existing row only when it already describes the same image and demands no
  # variable this service does not have, which keeps re-importing the same compose file
  # idempotent. A genuinely different stack that happens to name a service `db` or `redis`
  # gets its own template instead of overwriting someone else's. Nothing here mutates a
  # shared row.
  defp resolve_compose_template(slug, attrs) do
    case Catalog.get_app_template_by_slug(slug) do
      {:ok, template} ->
        if template.image == attrs.image and
             (template.required_env || []) -- attrs.required_env == [],
           do: {:ok, template},
           else: create_template(%{attrs | slug: unique_slug(slug)})

      {:error, :not_found} ->
        create_template(attrs)
    end
  end

  # `{:error, message}` rather than nil, because the alternative is what this used to do:
  # swallow the changeset, hand back nil, and let the caller's `reject(&is_nil/1)` delete
  # the service. A compose file whose folder mount could not be resolved imported to
  # NOTHING — no template, no deployment — under a flash that said "Could not start the
  # deployment", which names neither the service nor the reason.
  defp create_template(attrs) do
    case Catalog.create_app_template(attrs) do
      {:ok, template} -> {:ok, template}
      {:error, changeset} -> {:error, changeset_message(changeset)}
    end
  end

  # One definition, shared with the deployment page — see `Homelab.ChangesetErrors`.
  # The copy that lived here printed the raw field name in front of every message, which
  # reads as "network parent id Docker Swarm cannot share a network namespace".
  defp changeset_message(%Ecto.Changeset{} = changeset),
    do: Homelab.ChangesetErrors.to_sentence(changeset)

  # The typed reasons `create_and_deploy_release/2` refuses with, in words. Anything
  # else keeps its shape via `inspect/1`.
  defp deploy_error_message({:missing_required_env, keys}),
    do: "these environment variables have no value: #{Enum.join(keys, ", ")}"

  defp deploy_error_message({:undecryptable_env, keys}), do: Environment.describe_unreadable(keys)

  defp deploy_error_message({:release_in_flight, _deployment_id}),
    do:
      "another deployment in this stack is already being provisioned. Wait for that " <>
        "release to finish and deploy again."

  defp deploy_error_message({:moving_to_own_network, _deployment_id}),
    do:
      "an app it is deployed with is being moved to another network. Deploy again " <>
        "once Settings › Infrastructure no longer shows it as moving."

  defp deploy_error_message({:netns_donor_not_running, _donor_id}),
    do:
      "the container this one routes through has no running container yet, so there is " <>
        "no network namespace to join. Deploy it first."

  defp deploy_error_message({:netns_donor_missing, _donor_id}),
    do:
      "the container this one routes through no longer exists. Pick another on the Network step."

  defp deploy_error_message(reason), do: inspect(reason)

  # Indexes the config step's edited rows by the key the flattening deduped on.
  defp index_by(rows, key) do
    rows
    |> List.wrap()
    |> Enum.reject(&blank?(&1[key]))
    |> Map.new(&{to_string(&1[key]), &1})
  end

  # Overlays the operator's edits onto one service's rows, matched on `key` (with an
  # optional fallback key, since the compose parser names a mount path `path` and the
  # form names it `container_path`).
  #
  # Only rows this service actually declared are kept: a row the operator ADDED belongs
  # to whichever service they were looking at, and there is no way to know which — so
  # inventing an owner would silently attach one app's volume to another.
  defp apply_edits(rows, edited, key, fallback_key \\ nil) do
    rows
    |> List.wrap()
    |> Enum.map(fn row ->
      lookup = row[key] || (fallback_key && row[fallback_key])

      case Map.get(edited, to_string(lookup)) do
        nil -> row
        edit -> Map.merge(row, edit)
      end
    end)
  end

  # A variable is listed once for all the services that have it, with the value of the first.
  # What was typed over that value goes to the services that have it too: another service
  # with the same variable and another value, such as the password of a second database,
  # keeps its own.
  defp apply_env_edits(rows, edited) do
    rows
    |> List.wrap()
    |> Enum.map(&apply_env_edit(&1, edited[&1["key"]]))
  end

  defp apply_env_edit(row, nil), do: row

  defp apply_env_edit(row, %{"value" => typed, "listed" => listed} = edit) do
    row = Map.put(row, "secret", env_secret?(edit))
    if row["value"] == listed, do: Map.put(row, "value", typed), else: row
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  defp unique_slug(slug), do: "#{slug}-#{System.unique_integer([:positive]) |> rem(10_000)}"

  # `[]` from a compose service that declared no ports means "nothing to publish", but an
  # empty override is NOT the same as no override — `Access.effective_ports/1` inherits
  # only on nil, so storing [] would win over the template rather than defer to it.
  defp blank_to_nil_list([]), do: nil
  defp blank_to_nil_list(nil), do: nil
  defp blank_to_nil_list(list), do: list

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> then(fn s -> if String.length(s) < 2, do: "custom-app", else: s end)
  end

  # A slug collision used to silently discard the image the operator just typed: the
  # existing template was reused as-is, so asking for `nginx:1.25` deployed whatever the
  # old template said, with no warning. Rewriting the template instead would be worse —
  # it is shared, so it would move every other deployment of that slug.
  #
  # So the typed image becomes this DEPLOYMENT's override, which is exactly what
  # per-deployment images are for.
  #
  # A template that can't be saved is returned as its changeset: a deploy needs a saved
  # template to point at.
  defp custom_template(slug, image, template_attrs) do
    case Catalog.get_app_template_by_slug(slug) do
      {:ok, t} ->
        {:ok, {t, if(t.image == image, do: nil, else: image)}}

      {:error, :not_found} ->
        with {:ok, t} <- Catalog.create_app_template(template_attrs), do: {:ok, {t, nil}}
    end
  end

  defp get_or_create_template_from_entry(entry) do
    slug = slugify(entry.name)

    case Catalog.get_app_template_by_slug(slug) do
      {:ok, template} ->
        template

      {:error, :not_found} ->
        image_slug =
          entry.name
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9._-]+/, "-")
          |> String.trim("-")

        image =
          cond do
            entry.full_ref && entry.full_ref != "" -> entry.full_ref
            entry.namespace -> "#{entry.namespace}/#{image_slug}:latest"
            true -> "#{image_slug}:latest"
          end

        # Through VolumeSpec, and carrying `type`/`source` — dropping them here forced
        # every catalog app onto a managed volume regardless of what the entry said, so
        # an app meant to read an existing library came up pointed at an empty one.
        volumes =
          Enum.map(entry.required_volumes, fn vol ->
            VolumeSpec.normalize(%{
              "container_path" => vol["container_path"] || vol["path"],
              "type" => vol["type"],
              "source" => vol["source"],
              "description" => vol["description"],
              "optional" => vol["optional"]
            })
          end)

        ports =
          Enum.map(entry.required_ports, fn port ->
            %{
              "internal" => port["internal"],
              "external" => port["external"],
              "description" => port["description"],
              "role" => port["role"] || "other",
              "optional" => port["optional"] || false,
              "published" => port["published"] || false
            }
          end)

        attrs = %{
          slug: slug,
          name: entry.name,
          version: entry.version || "latest",
          image: image,
          description: entry.description,
          source: to_string(entry.source),
          source_id: entry.full_ref,
          logo_url: entry.logo_url,
          category: List.first(entry.categories || []),
          required_env: entry.required_env || [],
          default_env: entry.default_env || %{},
          env_schema: entry.env_schema,
          volumes: volumes,
          ports: ports,
          # What the app needs from the kernel, and whether it can host other
          # containers' networking. `blank_to_nil_list` so an entry that declares none
          # leaves the columns NULL rather than storing an empty override.
          capabilities_add: blank_to_nil_list(entry.capabilities_add),
          capabilities_drop: blank_to_nil_list(entry.capabilities_drop),
          devices: blank_to_nil_list(entry.devices),
          sysctls: entry.sysctls || %{},
          netns_donor_kind: entry.netns_donor_kind
        }

        case Catalog.create_app_template(attrs) do
          {:ok, template} -> template
          {:error, _} -> struct(Homelab.Catalog.AppTemplate, Map.put(attrs, :id, nil))
        end
    end
  end

  defp encode_entry(entry) do
    entry
    |> Map.from_struct()
    |> Map.put(:source, to_string(entry.source))
    |> Jason.encode!()
  end

  defp parse_entry(json) do
    data = Jason.decode!(json)

    struct(CatalogEntry, %{
      name: data["name"],
      namespace: data["namespace"],
      description: data["description"],
      logo_url: data["logo_url"],
      version: data["version"],
      source: data["source"],
      full_ref: data["full_ref"],
      project_url: data["project_url"],
      setup_url: data["setup_url"],
      categories: data["categories"] || [],
      architectures: data["architectures"] || [],
      required_ports: data["required_ports"] || [],
      required_volumes: data["required_volumes"] || [],
      default_env: data["default_env"] || %{},
      required_env: data["required_env"] || [],
      env_schema: Map.get(data, "env_schema", %{}),
      # `encode_entry/1` serializes the WHOLE struct, but this rebuilds it field by field
      # — so anything omitted here silently reverts to its defstruct default. Leaving
      # these five out meant the catalog's Gluetun entry round-tripped through the picker
      # with NET_ADMIN, /dev/net/tun and its sysctl stripped, and deployed a VPN client
      # that cannot open a tunnel while reporting success.
      capabilities_add: data["capabilities_add"] || [],
      capabilities_drop: data["capabilities_drop"] || [],
      devices: data["devices"] || [],
      sysctls: data["sysctls"] || %{},
      netns_donor_kind: data["netns_donor_kind"],
      alt_sources: data["alt_sources"] || [],
      stars: data["stars"] || 0,
      pulls: data["pulls"] || 0,
      official?: data["official?"] || false,
      deprecated?: data["deprecated?"] || false,
      auth_required?: data["auth_required?"] || false
    })
  end

  defp parse_port_params(ports), do: Homelab.Deployments.ConfigForm.parse_ports(ports)

  # Through VolumeSpec, so `type`/`source` survive. This used to rebuild each volume from
  # container_path alone and write the result back to the SHARED template (see
  # deploy/deploy_compose) -- which erased the host path of every folder mount
  # on that template, for every deployment of it, on one visit to the wizard.
  # A row that names a volume the daemon ALREADY has is borrowed: this deployment did not
  # create it, and deleting the app must not read as deleting that data. Compared against
  # the template's own rows so a volume this app already owns is not re-read as borrowed
  # the second time it is deployed.
  defp volume_source_label("bind"), do: "Host folder"
  defp volume_source_label("shared"), do: "Shared volume"
  defp volume_source_label(_kind), do: "Volume name"

  # The host's volumes plus the one this row already names — a compose file or a catalog
  # entry can name a volume this host has never had, and a dropdown with no option for it
  # would drop it the moment the step renders.
  defp shared_volume_options(vol, known_volumes) do
    case vol["source"] do
      source when is_binary(source) and source != "" ->
        known_volumes |> List.insert_at(0, source) |> Enum.uniq() |> Enum.sort()

      _ ->
        known_volumes
    end
  end

  # The name a managed row will be given, shown before the deploy that creates it.
  #
  # It is only knowable when ONE deployment comes out of this wizard: a compose import
  # applies these rows to every service it found, and each service is its own app with
  # its own derived name, so there is no single answer to show. Naming one of them would
  # be worse than naming none.
  defp managed_volume_name(vol, tenant, template, []) when not is_nil(tenant) do
    case vol["container_path"] || vol["path"] do
      path when is_binary(path) and path != "" and not is_nil(template) ->
        SpecBuilder.volume_name(tenant.slug, template.slug, path)

      _ ->
        @unnamed_managed_volume
    end
  end

  defp managed_volume_name(_vol, _tenant, _template, _compose_services),
    do: @unnamed_managed_volume

  defp parse_volume_params(volumes, socket, template) do
    VolumeSpec.mark_borrowed(
      VolumeSpec.parse(volumes),
      (template && template.volumes) || [],
      socket.assigns.known_volumes
    )
  end
end
