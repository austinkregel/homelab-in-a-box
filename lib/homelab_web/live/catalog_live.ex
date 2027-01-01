defmodule HomelabWeb.CatalogLive do
  use HomelabWeb, :live_view

  alias Homelab.Catalog
  alias Homelab.Catalog.CatalogEntry
  alias Homelab.Catalog.Dedup
  alias Homelab.Catalog.Lookup
  alias Homelab.Deployments.Access
  alias Homelab.Deployments.ConfigForm
  alias Homelab.Deployments.Environment
  alias Homelab.Deployments.VolumeSpec
  alias Homelab.Catalog.MetadataEnricher
  alias Homelab.ChangesetErrors
  alias Homelab.ComputeAgent
  alias Homelab.Deployments
  alias Homelab.Observability.{Stack, StackInstall, Stacks}
  alias Homelab.Pluteus
  alias Homelab.SignInProvider
  alias Homelab.Stalwart

  alias Homelab.Tenants
  alias HomelabWeb.CatalogLive.{ComputeAgentStack, ObservabilityStack, PluteusStack}
  alias HomelabWeb.CatalogLive.StalwartStack
  alias HomelabWeb.OneLineInput
  alias HomelabWeb.SecretReveal

  # What each stack asks for before it is installed.
  @stack_installs %{
    "observability" => StackInstall,
    "pluteus" => Pluteus.Install,
    "compute-agent" => ComputeAgent.Install,
    "stalwart" => Stalwart.Install
  }

  @impl true
  def mount(_params, _session, socket) do
    tenants = Tenants.list_active_tenants()
    registries = Homelab.Config.registries()
    catalogs = Homelab.Config.application_catalogs()

    socket =
      socket
      |> assign(:page_title, "Catalog")
      |> assign(:tab, "search")
      |> assign(:search_query, "")
      |> assign(:search_results, [])
      |> assign(:selected_registry, nil)
      |> assign(:registries, registries)
      |> assign(:catalogs, catalogs)
      |> assign(:selected_template, nil)
      |> assign(:selected_entry, nil)
      |> assign(:enriching, false)
      |> assign(:deploy_form, nil)
      |> assign(:deploy_env, %{})
      |> assign(:revealed_env, MapSet.new())
      |> assign(:deploy_secrets, %{})
      |> assign(:custom_form, to_form(%{"image" => "", "tag" => "latest", "name" => ""}))
      |> assign(:search_loading, false)
      # The registries that answered the last search with an error, and the exit reason
      # when the search itself died.
      |> assign(:search_failures, [])
      |> assign(:search_failed, nil)
      |> assign(:curated_entries, [])
      # :loading until every source has answered, then :loaded; `{:failed, reason}` when
      # the load itself died. A source that answered with an error is in `curated_failures`.
      |> assign(:curated_status, :loading)
      |> assign(:curated_failures, [])
      |> assign(:show_all_registries, false)
      |> assign(:tenants, tenants)
      |> assign(:stack, installed_stack())
      |> assign(:pluteus_spaces, Pluteus.spaces())
      |> assign(:compute_agent_spaces, ComputeAgent.spaces())
      |> assign(:mail_server, Stalwart.server())
      # The install dialog's stack and form while it is open, why its last try failed, and
      # whether one is under way.
      |> assign(stack_install: nil, stack_form: nil, stack_error: nil)
      |> assign(installing_stack?: false, running_apps: 0)

    socket =
      if connected?(socket) do
        send(self(), :load_curated)
        socket
      else
        socket
      end

    {:ok, socket}
  end

  # The Workbench links here as `/catalog?template=<id>` to configure & deploy a
  # freshly-built image: open the deploy modal for that template.
  @impl true
  def handle_params(%{"template" => template_id}, _uri, socket) do
    case Integer.parse(template_id) do
      {id, _} ->
        case Catalog.get_app_template(id) do
          {:ok, template} ->
            {:noreply,
             socket
             |> stop_enrichment()
             |> assign(:selected_template, template)
             |> assign(:deploy_form, build_deploy_form(template))
             |> assign(:deploy_env, deploy_env(template))
             |> assign(:revealed_env, MapSet.new())
             |> assign(:deploy_secrets, %{})
             |> assign(:deploy_ports, template.ports || [])
             |> assign(:deploy_volumes, template.volumes || [])}

          _ ->
            {:noreply, socket}
        end

      :error ->
        {:noreply, socket}
    end
  end

  # Settings › Observability links here to install the stack.
  def handle_params(%{"install" => stack}, _uri, socket) when is_map_key(@stack_installs, stack),
    do: {:noreply, socket |> assign(:tab, "curated") |> open_stack_install(stack)}

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # A stack whose apps have all been deleted does not keep another from being installed.
  defp installed_stack do
    case Stacks.get() do
      %Stack{members: [_ | _]} = stack -> stack
      _ -> nil
    end
  end

  # There is one observability stack, and one mail server.
  defp open_stack_install(%{assigns: %{stack: %Stack{}}} = socket, "observability"), do: socket

  defp open_stack_install(%{assigns: %{mail_server: %Stalwart.Server{}}} = socket, "stalwart"),
    do: socket

  defp open_stack_install(socket, stack) do
    install = Map.fetch!(@stack_installs, stack)

    assign(socket,
      stack_install: install,
      stack_form: stack_form(install.changeset(install.new(), %{})),
      stack_error: nil,
      running_apps: Deployments.count_by_status().running
    )
  end

  defp stack_form(changeset), do: to_form(changeset, as: :stack)

  # The sources are browsed in a task, so the page keeps answering events while a slow
  # one is still fetching its index.
  @impl true
  def handle_info(:load_curated, socket) do
    sources = Homelab.Config.application_catalogs()

    {:noreply,
     socket
     |> assign(curated_status: :loading, curated_failures: [])
     |> start_async(:load_curated, fn -> Lookup.browse(sources) end)}
  end

  def handle_info({:curated_loaded, entries}, socket) do
    {:noreply, assign_curated(socket, entries, [])}
  end

  # Enrichment reports its stage as it goes; the modal shows a single spinner
  # while `enriching` is truthy, so we just keep it running.
  def handle_info({:enrichment_progress, _stage}, socket) do
    {:noreply, socket}
  end

  # Registries are searched in a task, like the curated sources, so the page keeps
  # answering events while a slow registry is still searching.
  def handle_info({:do_search, query, selected_registry}, socket) do
    searchable =
      if selected_registry do
        case Enum.find(socket.assigns.registries, &(&1.driver_id() == selected_registry)) do
          nil -> []
          mod -> [mod]
        end
      else
        socket.assigns.registries
      end

    {:noreply,
     socket
     |> assign(search_loading: true, search_failures: [], search_failed: nil)
     |> start_async(:search, fn -> Lookup.search(searchable, query) end)}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, :tab, tab)}
  end

  def handle_event("open_stack_install", %{"stack" => stack}, socket),
    do: {:noreply, open_stack_install(socket, stack)}

  def handle_event("close_stack_install", _params, %{assigns: %{installing_stack?: true}} = s),
    do: {:noreply, s}

  def handle_event("close_stack_install", _params, socket),
    do: {:noreply, assign(socket, stack_install: nil, stack_form: nil, stack_error: nil)}

  def handle_event("validate_stack_install", %{"stack" => params}, socket) do
    install = socket.assigns.stack_install
    changeset = install.changeset(install.new(), params)
    {:noreply, assign(socket, :stack_form, stack_form(Map.put(changeset, :action, :validate)))}
  end

  def handle_event("install_stack", _params, %{assigns: %{installing_stack?: true}} = socket),
    do: {:noreply, socket}

  # The install outlives the page: stopped halfway, it would leave apps nothing deploys.
  def handle_event("install_stack", %{"stack" => params}, socket) do
    %{current_user: user, stack_install: install} = socket.assigns

    {:noreply,
     socket
     |> assign(installing_stack?: true, stack_error: nil)
     |> start_async(:install_stack, fn ->
       Homelab.Workers.TaskSupervisor
       |> Task.Supervisor.async_nolink(fn -> install.run(params, user) end)
       |> Task.await(:infinity)
     end)}
  end

  def handle_event("search", params, socket) do
    query = Map.get(params, "query", "")
    registry = Map.get(params, "registry", "")
    selected = if registry == "", do: nil, else: registry

    socket =
      socket
      |> assign(:search_loading, true)
      |> assign(:search_query, query)
      |> assign(:selected_registry, selected)

    send(self(), {:do_search, query, selected})
    {:noreply, socket}
  end

  def handle_event("select_registry", %{"registry" => registry}, socket) do
    selected = if registry == "", do: nil, else: registry
    {:noreply, assign(socket, :selected_registry, selected)}
  end

  def handle_event("toggle_all_registries", _params, socket) do
    {:noreply, assign(socket, :show_all_registries, !socket.assigns.show_all_registries)}
  end

  def handle_event("select_entry", %{"entry" => entry_json}, socket) do
    entry = parse_entry(entry_json)
    template = get_or_create_template_from_entry(entry)
    deploy_form = build_deploy_form(template)

    socket =
      socket
      |> assign(:selected_entry, entry)
      |> assign(:selected_template, template)
      |> assign(:deploy_form, deploy_form)
      |> assign(:deploy_env, deploy_env(template))
      |> assign(:revealed_env, MapSet.new())
      |> assign(:deploy_secrets, %{})
      |> assign(:deploy_ports, template.ports || [])
      |> assign(:deploy_volumes, template.volumes || [])
      |> start_enrichment(entry)

    {:noreply, socket}
  end

  def handle_event("deploy_custom", %{"image" => image, "name" => name}, socket)
      when image == "" or name == "" do
    {:noreply, put_flash(socket, :error, "Image and name are required.")}
  end

  def handle_event("deploy_custom", %{"image" => image, "tag" => tag, "name" => name}, socket) do
    full_image = if String.contains?(image, ":"), do: image, else: "#{image}:#{tag}"
    slug = "custom-#{slugify(name)}-#{System.unique_integer([:positive]) |> rem(10000)}"

    template_attrs = %{
      slug: slug,
      name: name,
      version: tag,
      image: full_image,
      description: "Custom deployment",
      source: "custom",
      source_id: full_image,
      required_env: [],
      default_env: %{},
      volumes: []
    }

    case Catalog.create_app_template(template_attrs) do
      {:ok, template} ->
        deploy_form =
          to_form(%{"tenant_id" => "", "domain" => "", "env" => %{}})

        {:noreply,
         socket
         |> stop_enrichment()
         # A custom image comes from no catalog entry, so the dialog shows no entry's docs.
         |> assign(:selected_entry, nil)
         |> assign(:selected_template, template)
         |> assign(:deploy_form, deploy_form)
         |> assign(:deploy_env, deploy_env(template))
         |> assign(:revealed_env, MapSet.new())
         |> assign(:deploy_secrets, %{})
         |> assign(:deploy_ports, template.ports || [])
         |> assign(:deploy_volumes, template.volumes || [])
         |> assign(:tab, "curated")}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, "Failed to create: #{inspect(changeset.errors)}")}
    end
  end

  def handle_event("close_deploy", _params, socket) do
    {:noreply,
     socket
     |> stop_enrichment()
     |> assign(:selected_template, nil)
     |> assign(:selected_entry, nil)}
  end

  # The deploy form had no `phx-change` at all, so nothing the operator typed reached the
  # assigns until submit. That is why the Storage select could not reveal the "Host
  # folder" field next to it, and why adding or removing a row discarded every edit made
  # to the other rows. Same shape as the Settings DNS form.
  def handle_event("deploy_config_changed", params, socket) do
    {:noreply,
     socket
     |> assign(:deploy_ports, sync_rows(params["ports"], socket.assigns.deploy_ports))
     |> assign(:deploy_volumes, sync_rows(params["volumes"], socket.assigns.deploy_volumes))
     |> assign(:deploy_env, typed_env(socket.assigns.deploy_env, params["env"]))}
  end

  def handle_event("add_port", _params, socket) do
    ports =
      (socket.assigns.deploy_ports || []) ++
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

    {:noreply, assign(socket, :deploy_ports, ports)}
  end

  def handle_event("remove_port", %{"index" => idx}, socket) do
    ports = List.delete_at(socket.assigns.deploy_ports || [], String.to_integer(idx))
    {:noreply, assign(socket, :deploy_ports, ports)}
  end

  def handle_event("add_volume", _params, socket) do
    volumes =
      (socket.assigns.deploy_volumes || []) ++
        [
          %{
            "container_path" => "",
            "description" => "",
            "optional" => "true",
            "type" => "volume",
            "source" => "",
            "read_only" => false
          }
        ]

    {:noreply, assign(socket, :deploy_volumes, volumes)}
  end

  def handle_event("remove_volume", %{"index" => idx}, socket) do
    volumes = List.delete_at(socket.assigns.deploy_volumes || [], String.to_integer(idx))
    {:noreply, assign(socket, :deploy_volumes, volumes)}
  end

  def handle_event("add_env_var", _params, socket) do
    template = socket.assigns.selected_template
    default_env = template.default_env || %{}
    new_key = "NEW_VAR_#{map_size(default_env) + 1}"
    updated_env = Map.put(default_env, new_key, "")
    updated_template = struct(template, %{default_env: updated_env})

    {:noreply,
     socket
     |> assign(:selected_template, updated_template)
     |> assign(:deploy_form, build_deploy_form(updated_template))
     |> assign(:deploy_env, deploy_env(updated_template, socket.assigns.deploy_env))}
  end

  def handle_event("remove_env_var", %{"key" => key}, socket) do
    template = socket.assigns.selected_template
    default_env = Map.delete(template.default_env || %{}, key)
    required_env = Enum.reject(template.required_env || [], &(&1 == key))
    updated_template = struct(template, %{default_env: default_env, required_env: required_env})

    {:noreply,
     socket
     |> assign(:selected_template, updated_template)
     |> assign(:deploy_form, build_deploy_form(updated_template))
     |> assign(:deploy_env, deploy_env(updated_template, socket.assigns.deploy_env))
     |> assign(:revealed_env, MapSet.delete(socket.assigns.revealed_env, key))}
  end

  def handle_event("toggle_env_visibility", %{"secret" => key}, socket) do
    {:noreply,
     assign(socket, :revealed_env, SecretReveal.toggle(socket.assigns.revealed_env, key))}
  end

  def handle_event("toggle_env_secret", %{"key" => key}, socket) do
    %{deploy_secrets: secrets, selected_template: template} = socket.assigns
    secret? = env_secret?(secrets, template, key)
    {:noreply, assign(socket, :deploy_secrets, Map.put(secrets, key, not secret?))}
  end

  def handle_event(
        "deploy",
        %{"tenant_id" => tenant_id, "exposure_mode" => exposure_mode} = params,
        socket
      ) do
    template = socket.assigns.selected_template

    # A variable left blank is not set.
    env =
      for {key, value} <- typed_env(socket.assigns.deploy_env, params["env"]),
          value not in [nil, ""],
          into: %{} do
        secret? = env_secret?(socket.assigns.deploy_secrets, template, key)
        {key, %{"value" => value, "secret" => secret?}}
      end

    volumes = parse_volume_params(params["volumes"])

    # Access model: only :host binds host ports — mark every listed port published
    # in that mode; proxy/internal never bind, so publish stays off.
    ports =
      params["ports"]
      |> parse_port_params()
      |> Enum.map(&Map.put(&1, "published", exposure_mode == "host"))

    # A domain only applies to reverse-proxy access.
    domain = if exposure_mode in ~w(public sso_protected private), do: params["domain"], else: nil

    # Everything the operator edited here belongs to THIS deployment, never to the
    # template.
    #
    # This used to write ports, volumes and exposure_mode back onto `app_templates` —
    # a row every space shares. Deploying nginx into space B with different ports
    # rewrote the template that space A's existing deployment inherits from, and space A
    # picked up B's ports on its next converge. Commit eb1fecf established exactly this
    # rule for the deploy wizard ("never rewrite a shared template on deploy") and this
    # path was missed.
    #
    # The guards made it worse rather than better: `ports != template.ports` compared a
    # freshly-parsed map against a stored one with different keys, so it was always true
    # and the write always happened.
    #
    # `blank_to_nil_list` because an empty override is NOT "inherit" — `Access` inherits
    # only on nil, so storing [] would win over the template rather than defer to it.
    attrs = %{
      tenant_id: String.to_integer(tenant_id),
      app_template_id: template.id,
      domain: domain,
      env: env,
      ports_override: blank_to_nil_list(ports),
      volumes_override: blank_to_nil_list(volumes),
      exposure_mode_override: exposure_mode
    }

    # This path has no domains editor, so a template's suggested additional domains (the
    # Synapse /.well-known/matrix row) are resolved against the primary domain and applied
    # directly. Only for proxy access — `domain` is nil otherwise — and only when they
    # actually resolve (a bare apex has no parent to delegate from).
    attrs =
      case domain && Catalog.resolve_suggested_domains(template, domain) do
        [_ | _] = resolved -> Map.put(attrs, :additional_domains, resolved)
        _ -> attrs
      end

    case Homelab.Deployments.deploy_now(attrs) do
      {:ok, _deployment} ->
        {:noreply,
         socket
         |> stop_enrichment()
         |> assign(:selected_template, nil)
         |> assign(:selected_entry, nil)
         |> put_flash(:info, "#{template.name} deployment started!")}

      {:error, %Ecto.Changeset{} = changeset} ->
        why = ChangesetErrors.to_sentence(changeset)
        {:noreply, put_flash(socket, :error, "Deployment failed: #{why}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Deployment failed: #{inspect(reason)}")}
    end
  end

  # The dialog's Access select always posts a value. A deploy without one is refused
  # rather than given an access the operator never chose.
  def handle_event("deploy", %{"tenant_id" => _tenant_id}, socket) do
    {:noreply, put_flash(socket, :error, "Deployment failed: no access was chosen.")}
  end

  @impl true
  def handle_async(:install_stack, {:ok, {:ok, %{release: release} = result}}, socket) do
    {:noreply,
     socket
     |> put_flash(:info, socket.assigns.stack_install.installed(result))
     |> push_navigate(to: ~p"/deployments/#{release.deployment_id}?tab=releases")}
  end

  def handle_async(
        :install_stack,
        {:ok, {:error, %Ecto.Changeset{data: %install{}} = changeset}},
        %{assigns: %{stack_install: install}} = socket
      ),
      do: {:noreply, assign(socket, installing_stack?: false, stack_form: stack_form(changeset))}

  def handle_async(:install_stack, {:ok, {:error, reason}}, socket),
    do: {:noreply, stack_not_installed(socket, reason)}

  def handle_async(:install_stack, {:exit, reason}, socket),
    do: {:noreply, stack_not_installed(socket, reason)}

  def handle_async(:load_curated, {:ok, results}, socket) do
    {:noreply, assign_curated(socket, Lookup.entries(results), Lookup.failures(results))}
  end

  def handle_async(:load_curated, {:exit, reason}, socket) do
    {:noreply, assign(socket, :curated_status, {:failed, reason})}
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

  def handle_async(:enrichment, {:ok, {:ok, enriched_entry}}, socket) do
    {:noreply, apply_enrichment(socket, enriched_entry)}
  end

  # Closing the dialog cancels its enrichment; that is not a failure.
  def handle_async(:enrichment, {:exit, {:shutdown, :cancel}}, socket) do
    {:noreply, socket}
  end

  # Enrichment crashed. Nothing extra is known about the image, and the operator
  # configures it by hand; clearing :enriching puts the form back in place of the
  # skeleton.
  def handle_async(:enrichment, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:enriching, false)
     |> put_flash(
       :info,
       "Couldn't inspect that image (#{enrichment_failure(reason)}) — configure its ports and volumes by hand below."
     )}
  end

  defp stack_not_installed(socket, reason) do
    error = socket.assigns.stack_install.describe(reason)
    assign(socket, installing_stack?: false, stack_error: error)
  end

  defp assign_curated(socket, entries, failures) do
    assign(socket,
      curated_entries: Dedup.deduplicate_entries(entries),
      curated_failures: failures,
      curated_status: :loaded
    )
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
      <.page_header id="catalog-header" title="Catalog">
        <:fact :if={@tab == "curated" && @curated_entries != []}>
          <span id="catalog-apps-shown">
            {filtered_entry_count(@curated_entries, @show_all_registries)} of {length(
              @curated_entries
            )} apps shown
          </span>
        </:fact>
        <:actions :if={@tab == "curated" && @curated_entries != []}>
          <button
            id="catalog-show-all-registries"
            type="button"
            phx-click="toggle_all_registries"
            aria-pressed={to_string(@show_all_registries)}
            class={["hl-btn hl-btn-secondary", @show_all_registries && "hl-primary"]}
          >
            <.icon
              name={if(@show_all_registries, do: "hero-eye", else: "hero-eye-slash")}
              class="hl-icon size-4"
            />
            {if(@show_all_registries, do: "Showing all registries", else: "Show all registries")}
          </button>
        </:actions>
      </.page_header>

      <%!-- Search first; curated sources (off by default) last. A block wrapper keeps
            the inline bar from stretching across the column. --%>
      <div>
        <.segmented id="catalog-tabs" label="Catalog source" hang>
          <:option
            id="catalog-tab-search"
            selected={@tab == "search"}
            phx-click="switch_tab"
            phx-value-tab="search"
          >
            Search
          </:option>
          <:option
            id="catalog-tab-custom"
            selected={@tab == "custom"}
            phx-click="switch_tab"
            phx-value-tab="custom"
          >
            Custom
          </:option>
          <:option
            id="catalog-tab-curated"
            selected={@tab == "curated"}
            phx-click="switch_tab"
            phx-value-tab="curated"
          >
            Curated
          </:option>
        </.segmented>
      </div>

      <div :if={@tab == "curated"} id="catalog-curated" class="flex flex-col gap-6">
        <.item_list id="catalog-stacks">
          <.list_head title="Stacks" sub="4 stacks" />
          <ObservabilityStack.row stack={@stack} />
          <PluteusStack.row spaces={@pluteus_spaces} />
          <ComputeAgentStack.row spaces={@compute_agent_spaces} />
          <StalwartStack.row server={@mail_server} />
        </.item_list>
        <.empty_state
          :if={@curated_entries == [] && @catalogs == []}
          id="catalog-curated-empty"
          icon="hero-book-open"
          title="No catalog sources configured"
        >
          Use <.link phx-click="switch_tab" phx-value-tab="search">Search</.link>
          or <.link phx-click="switch_tab" phx-value-tab="custom">Custom</.link>
          to add an app.
        </.empty_state>
        <div
          :if={@catalogs != [] && @curated_status == :loading && connected?(@socket)}
          id="catalog-curated-loading"
          class="hl-row justify-center py-12 text-ink-muted"
        >
          <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-5" /></span>
          <span>Loading curated catalog...</span>
        </div>
        <p
          :if={@curated_entries == [] && @catalogs != [] && !connected?(@socket)}
          id="catalog-curated-disconnected"
          class="py-12 text-center text-ink-muted"
        >
          Connect to load the catalog.
        </p>
        <.notice
          :if={match?({:failed, _}, @curated_status)}
          id="catalog-curated-error"
          tone="error"
          title="Could not load the curated catalog"
        >
          Reload the page to try again.
          <:details>{curated_failed_reason(@curated_status)}</:details>
        </.notice>
        <.notice
          :if={@curated_failures != []}
          id="catalog-curated-error"
          tone="error"
          title={sources_failed_title(@curated_failures)}
        >
          <span :for={failure <- @curated_failures} class="block">
            {failure.source}: <span class="hl-mono">{failure.reason}</span>
          </span>
        </.notice>
        <.empty_state
          :if={
            @catalogs != [] && @curated_status == :loaded && @curated_entries == [] &&
              @curated_failures == []
          }
          id="catalog-curated-none"
          icon="hero-book-open"
          title="The catalog sources list no apps"
        >
          Enable more sources under <.link navigate={~p"/settings?section=catalog"}>Settings → Catalog</.link>.
        </.empty_state>
        <.item_list
          :for={
            {category, entries} <-
              group_by_category(filter_by_registry(@curated_entries, @show_all_registries))
          }
          id={"catalog-category-#{dom_key(category)}"}
        >
          <.list_head title={category} sub={apps_label(length(entries))} />
          <.catalog_entry_row :for={entry <- entries} entry={entry} />
        </.item_list>
      </div>

      <div :if={@tab == "search"} id="catalog-search" class="flex flex-col gap-4">
        <form id="catalog-search-form" phx-submit="search" class="hl-row flex-nowrap">
          <select
            id="catalog-search-registry"
            name="registry"
            phx-change="select_registry"
            aria-label="Registry"
            class="hl-input w-48 flex-none"
          >
            <option value="">All registries</option>
            <option
              :for={reg <- @registries}
              value={reg.driver_id()}
              selected={@selected_registry == reg.driver_id()}
            >
              {reg.display_name()}
            </option>
          </select>
          <div class="hl-search flex-1">
            <.icon name="hero-magnifying-glass" class="hl-icon size-4" />
            <input
              id="catalog-search-query"
              type="text"
              name="query"
              value={@search_query}
              placeholder="Search images..."
              aria-label="Search images"
              class="hl-input"
            />
          </div>
          <button id="catalog-search-submit" type="submit" class="hl-btn hl-btn-primary">
            Search
          </button>
        </form>
        <div
          :if={@search_loading}
          id="catalog-search-loading"
          class="hl-row justify-center py-8 text-ink-subtle"
          role="status"
          aria-label="Searching"
        >
          <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-6" /></span>
        </div>
        <.item_list :if={!@search_loading && @search_results != []} id="catalog-search-results">
          <.search_result_row
            :for={{entry, idx} <- Enum.with_index(@search_results)}
            id={"search-result-#{idx}"}
            entry={entry}
          />
        </.item_list>
        <.notice
          :if={!@search_loading && @search_failed}
          id="catalog-search-error"
          tone="error"
          title="The search stopped before the registries answered"
        >
          Search again to retry.
          <:details>{Exception.format_exit(@search_failed)}</:details>
        </.notice>
        <.notice
          :if={!@search_loading && @search_failures != []}
          id="catalog-search-error"
          tone="error"
          title={registries_failed_title(@search_failures)}
        >
          <span :for={failure <- @search_failures} class="block">
            {failure.source}: <span class="hl-mono">{failure.reason}</span>
          </span>
        </.notice>
        <.empty_state
          :if={
            !@search_loading && @search_results == [] && @search_query != "" &&
              @search_failures == [] && !@search_failed
          }
          id="catalog-search-empty"
          icon="hero-magnifying-glass"
          title="No results found"
        >
          No image matches “{@search_query}”.
        </.empty_state>
      </div>

      <div :if={@tab == "custom"} id="catalog-custom" class="hl-card max-w-md">
        <.form
          for={@custom_form}
          id="custom-deploy-form"
          phx-submit="deploy_custom"
          class="hl-card-body flex flex-col gap-2"
        >
          <.input
            field={@custom_form[:image]}
            type="text"
            label="Image"
            placeholder="nginx or ghcr.io/owner/repo"
            class="hl-input hl-mono"
          />
          <.input
            field={@custom_form[:tag]}
            type="text"
            label="Tag"
            placeholder="latest"
            class="hl-input hl-mono"
          />
          <.input field={@custom_form[:name]} type="text" label="Display name" placeholder="My App" />
          <.button
            id="custom-deploy-submit"
            type="submit"
            label="Deploy"
            class="hl-btn hl-btn-primary w-full justify-center"
          />
        </.form>
      </div>

      <ObservabilityStack.install_dialog
        :if={@stack_install == StackInstall}
        form={@stack_form}
        installing?={@installing_stack?}
        error={@stack_error}
        running={@running_apps}
      />

      <PluteusStack.install_dialog
        :if={@stack_install == Pluteus.Install}
        form={@stack_form}
        installing?={@installing_stack?}
        error={@stack_error}
      />

      <ComputeAgentStack.install_dialog
        :if={@stack_install == ComputeAgent.Install}
        form={@stack_form}
        installing?={@installing_stack?}
        error={@stack_error}
      />

      <StalwartStack.install_dialog
        :if={@stack_install == Stalwart.Install}
        form={@stack_form}
        installing?={@installing_stack?}
        error={@stack_error}
      />

      <div
        :if={@selected_template}
        id="deploy-modal"
        class="hl-overlay fixed inset-0 z-50 rounded-none"
        phx-window-keydown="close_deploy"
        phx-key="escape"
      >
        <div
          id="deploy-modal-panel"
          class="hl-dialog flex max-h-[90vh] max-w-xl flex-col"
          role="dialog"
          aria-modal="true"
          aria-labelledby="deploy-modal-title"
          phx-click-away="close_deploy"
        >
          <div class="hl-dialog-head">
            <span
              :if={@selected_template.logo_url}
              class="hl-tile hl-tile-lg overflow-hidden bg-base-100"
            >
              <img src={@selected_template.logo_url} alt="" class="size-full object-contain" />
            </span>
            <.tile
              :if={!@selected_template.logo_url}
              icon={app_icon(@selected_template.slug)}
              size="lg"
              tone="primary"
            />
            <div class="min-w-0">
              <h3 id="deploy-modal-title" class="truncate">Deploy {@selected_template.name}</h3>
              <div class="hl-row">
                <span id="deploy-version" class="hl-mono hl-subtle">
                  v{@selected_template.version}
                </span>
                <.exposure_pill mode={@selected_template.exposure_mode} />
              </div>
            </div>
          </div>

          <div class="hl-dialog-body flex min-h-0 flex-1 flex-col gap-5 overflow-y-auto">
            <div
              :if={@enriching}
              id="deploy-enriching"
              class="overflow-hidden rounded-md border border-line bg-base-200"
              role="status"
            >
              <div class="hl-row border-b border-line px-4 py-3 text-xs font-semibold text-ink-muted">
                <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-3.5" /></span>
                Inspecting image and scanning repository...
              </div>
              <div class="flex flex-col gap-3 p-4">
                <div class="h-4 w-3/4 animate-pulse rounded bg-base-300"></div>
                <div class="h-4 w-1/2 animate-pulse rounded bg-base-300"></div>
                <div class="h-4 w-2/3 animate-pulse rounded bg-base-300"></div>
              </div>
            </div>
            <.deploy_docs_link
              :if={!@enriching}
              entry={@selected_entry}
            />

            <.form
              for={@deploy_form}
              id="deploy-form"
              phx-change="deploy_config_changed"
              phx-submit="deploy"
              class="flex flex-col gap-5"
            >
              <div id="deploy-ports" class="flex flex-col gap-2">
                <h4 class="flex items-center gap-1.5 text-sm font-semibold text-ink">
                  <.icon name="hero-signal-mini" class="size-4 text-ink-subtle" /> Ports
                </h4>
                <div
                  :for={{port, idx} <- Enum.with_index(@deploy_ports)}
                  id={"deploy-port-#{idx}"}
                  class="flex flex-col gap-2 rounded-md border border-line p-3"
                >
                  <div class="hl-row flex-nowrap">
                    <span
                      :if={port["description"] && port["description"] != ""}
                      class="truncate text-xs text-ink-muted"
                    >
                      {port["description"]}
                    </span>
                    <.requirement_tag optional={optional?(port["optional"])} />
                    <button
                      type="button"
                      phx-click="remove_port"
                      phx-value-index={idx}
                      class="hl-btn hl-btn-icon size-7"
                      aria-label="Remove port"
                      title="Remove port"
                    >
                      <.icon name="hero-x-mark-mini" class="size-4" />
                    </button>
                  </div>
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
                  <div class="flex items-end gap-2">
                    <label class="hl-field flex-1">
                      Host
                      <input
                        type="text"
                        name={"ports[#{idx}][external]"}
                        value={port["external"] || port["internal"]}
                        placeholder="8080"
                        class="hl-input hl-mono"
                      />
                    </label>
                    <span class="pb-2 text-ink-faint">:</span>
                    <label class="hl-field flex-1">
                      Container
                      <input
                        type="text"
                        name={"ports[#{idx}][internal]"}
                        value={port["internal"] || ""}
                        placeholder="80"
                        class="hl-input hl-mono"
                      />
                    </label>
                    <%!-- The protocol had no input at all, so `Access.port_protocol/1`
                          fell through to "tcp" and a UDP port (DNS, WireGuard, a game
                          server) was silently downgraded on every deploy from here. --%>
                    <label class="hl-field w-20 flex-none">
                      Proto
                      <select name={"ports[#{idx}][protocol]"} class="hl-input px-2">
                        <option
                          :for={proto <- ~w(tcp udp)}
                          value={proto}
                          selected={proto == Access.port_protocol(port)}
                        >
                          {String.upcase(proto)}
                        </option>
                      </select>
                    </label>
                    <label class="hl-field w-28 flex-none">
                      Role
                      <select name={"ports[#{idx}][role]"} class="hl-input px-2">
                        <option
                          :for={
                            {label, value} <- Homelab.Catalog.Enrichers.PortRoles.available_roles()
                          }
                          value={value}
                          selected={value == (port["role"] || "other")}
                        >
                          {label}
                        </option>
                      </select>
                    </label>
                  </div>
                  <p
                    :if={(port["role"] || "other") == "web"}
                    class="flex items-center gap-1 text-xs text-info-text"
                  >
                    <.icon name="hero-globe-alt-mini" class="size-3.5 flex-none" />
                    In reverse-proxy access this port is reached through Traefik; it binds to the host only with "Host ports" access.
                  </p>
                </div>
                <button
                  id="deploy-add-port"
                  type="button"
                  phx-click="add_port"
                  class="hl-btn hl-btn-sm self-start text-primary-text"
                >
                  <.icon name="hero-plus-mini" class="size-4" /> Add port
                </button>
              </div>

              <div id="deploy-volumes" class="flex flex-col gap-2">
                <h4 class="flex items-center gap-1.5 text-sm font-semibold text-ink">
                  <.icon name="hero-circle-stack-mini" class="size-4 text-ink-subtle" /> Volumes
                </h4>
                <div
                  :for={{vol, idx} <- Enum.with_index(@deploy_volumes)}
                  id={"deploy-volume-#{idx}"}
                  class="flex flex-col gap-2 rounded-md border border-line p-3"
                >
                  <div class="hl-row flex-nowrap">
                    <span
                      :if={vol["description"] && vol["description"] != ""}
                      class="truncate text-xs text-ink-muted"
                    >
                      {vol["description"]}
                    </span>
                    <.requirement_tag optional={optional?(vol["optional"])} />
                    <button
                      type="button"
                      phx-click="remove_volume"
                      phx-value-index={idx}
                      class="hl-btn hl-btn-icon size-7"
                      aria-label="Remove volume"
                      title="Remove volume"
                    >
                      <.icon name="hero-x-mark-mini" class="size-4" />
                    </button>
                  </div>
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
                  <div class="flex items-end gap-2">
                    <%!-- Storage and host folder had NO inputs here, so a template
                          nominating a bind mount round-tripped through this form as a
                          bare container path: VolumeSpec then inferred a managed
                          volume, and the app came up mounting an empty one where the
                          operator's data was. --%>
                    <label class="hl-field w-28 flex-none">
                      Storage
                      <select name={"volumes[#{idx}][type]"} class="hl-input px-2">
                        <option value="volume" selected={vol["type"] != "bind"}>Managed</option>
                        <option value="bind" selected={vol["type"] == "bind"}>Folder</option>
                      </select>
                    </label>
                    <label :if={vol["type"] == "bind"} class="hl-field flex-1">
                      Host folder
                      <input
                        type="text"
                        name={"volumes[#{idx}][source]"}
                        value={vol["source"] || ""}
                        placeholder="/srv/media"
                        class="hl-input hl-mono"
                      />
                    </label>
                    <label class="hl-field flex-1">
                      Container path
                      <input
                        type="text"
                        name={"volumes[#{idx}][container_path]"}
                        value={vol["path"] || vol["container_path"]}
                        placeholder="/data"
                        class="hl-input hl-mono"
                      />
                    </label>
                    <label
                      class="flex h-9 flex-none cursor-pointer items-center gap-1.5 whitespace-nowrap text-xs text-ink-muted"
                      title="Mount read-only — the container cannot write through it"
                    >
                      <%!-- Carried so editing a template does not silently re-own a
                            volume it only borrows. --%>
                      <input
                        type="hidden"
                        name={"volumes[#{idx}][borrowed]"}
                        value={to_string(vol["borrowed"] == true)}
                      />
                      <input type="hidden" name={"volumes[#{idx}][read_only]"} value="false" />
                      <input
                        type="checkbox"
                        name={"volumes[#{idx}][read_only]"}
                        value="true"
                        checked={vol["read_only"] == true}
                        class="size-4 rounded border-line-strong accent-[color:var(--primary)]"
                      /> ro
                    </label>
                  </div>
                </div>
                <button
                  id="deploy-add-volume"
                  type="button"
                  phx-click="add_volume"
                  class="hl-btn hl-btn-sm self-start text-primary-text"
                >
                  <.icon name="hero-plus-mini" class="size-4" /> Add volume
                </button>
              </div>

              <label class="hl-field">
                Space
                <select id="deploy-space" name="tenant_id" class="hl-input" required>
                  <option value="" disabled selected>Select a space...</option>
                  <option :for={tenant <- @tenants} value={tenant.id}>
                    {tenant.name} ({tenant.slug})
                  </option>
                </select>
              </label>

              <label class="hl-field">
                <span>Domain <span class="hl-help ml-1">optional</span></span>
                <input
                  id="deploy-domain"
                  type="text"
                  name="domain"
                  placeholder={"#{@selected_template.slug}.yourdomain.com"}
                  class="hl-input hl-mono"
                />
                <span class="hl-help">
                  Setting a domain enables automatic reverse proxy via Traefik. The app will be accessible at this address on ports 80/443.
                </span>
              </label>

              <label class="hl-field">
                <span>Access <span class="hl-help ml-1">how it's reached</span></span>
                <select id="deploy-access" name="exposure_mode" class="hl-input">
                  <%!-- Opens on the template's exposure_mode: it is the app's default access. --%>
                  <option
                    :for={{value, label} <- deploy_access_options()}
                    value={value}
                    selected={value == to_string(@selected_template.exposure_mode)}
                    disabled={
                      value == "sso_protected" and sso_refusal() != nil and
                        @selected_template.exposure_mode != :sso_protected
                    }
                  >
                    {label}
                  </option>
                </select>
                <span :if={why = sso_refusal()} id="deploy-access-sso-refusal" class="hl-help">
                  SSO can't be chosen. {why}
                </span>
                <span class="hl-help">
                  Reverse proxy serves via Traefik at the domain above. Host ports bind the
                  container's ports to the host instead. Host network puts the container in the
                  host's own network namespace — nothing is mapped, and it's what apps doing
                  mDNS/SSDP discovery need. All are mutually exclusive.
                </span>
              </label>

              <div
                :if={@selected_template.required_env != []}
                id="deploy-required-env"
                class="flex flex-col gap-3"
              >
                <h4 class="flex items-center gap-1.5 text-sm font-semibold text-ink">
                  <.icon name="hero-key-mini" class="size-4 text-ink-subtle" /> Required configuration
                </h4>
                <div :for={env <- @selected_template.required_env} class="flex flex-col gap-1.5">
                  <div class="hl-row flex-nowrap">
                    <span class="hl-mono truncate text-xs text-ink-muted">{env}</span>
                    <.requirement_tag optional={false} />
                    <button
                      type="button"
                      phx-click="remove_env_var"
                      phx-value-key={env}
                      class="hl-btn hl-btn-icon size-7"
                      aria-label={"Remove #{env}"}
                      title="Remove variable"
                    >
                      <.icon name="hero-x-mark-mini" class="size-4" />
                    </button>
                    <.env_secret_switch
                      key={env}
                      secret={env_secret?(@deploy_secrets, @selected_template, env)}
                    />
                  </div>
                  <.secret_input
                    name={"env[#{env}]"}
                    value={@deploy_env[env]}
                    secret={env_secret?(@deploy_secrets, @selected_template, env)}
                    revealed={MapSet.member?(@revealed_env, env)}
                    toggle="toggle_env_visibility"
                    toggle_value={env}
                    field_label={env}
                    aria-label={env}
                    required
                    placeholder={"Enter #{humanize_env(env)}"}
                    class="hl-input"
                  />
                </div>
              </div>

              <div
                :if={map_size(@selected_template.default_env || %{}) > 0}
                id="deploy-default-env"
                class="flex flex-col gap-3"
              >
                <h4 class="flex items-center gap-1.5 text-sm font-semibold text-ink">
                  <.icon name="hero-cog-6-tooth-mini" class="size-4 text-ink-subtle" />
                  Environment defaults
                </h4>
                <div
                  :for={{key, val} <- @selected_template.default_env || %{}}
                  class="flex flex-col gap-1.5"
                >
                  <div class="hl-row flex-nowrap">
                    <span class="hl-mono truncate text-xs text-ink-muted">{key}</span>
                    <button
                      type="button"
                      phx-click="remove_env_var"
                      phx-value-key={key}
                      class="hl-btn hl-btn-icon size-7"
                      aria-label={"Remove #{key}"}
                      title="Remove variable"
                    >
                      <.icon name="hero-x-mark-mini" class="size-4" />
                    </button>
                    <.env_secret_switch
                      key={key}
                      secret={env_secret?(@deploy_secrets, @selected_template, key)}
                    />
                  </div>
                  <.secret_input
                    name={"env[#{key}]"}
                    value={Map.get(@deploy_env, key, val)}
                    secret={env_secret?(@deploy_secrets, @selected_template, key)}
                    revealed={MapSet.member?(@revealed_env, key)}
                    toggle="toggle_env_visibility"
                    toggle_value={key}
                    field_label={key}
                    aria-label={key}
                    class="hl-input"
                  />
                </div>
              </div>

              <button
                id="deploy-add-env"
                type="button"
                phx-click="add_env_var"
                class="hl-btn hl-btn-sm self-start text-primary-text"
              >
                <.icon name="hero-plus-mini" class="size-4" /> Add variable
              </button>
            </.form>
          </div>

          <div class="hl-dialog-foot">
            <button
              id="deploy-cancel"
              type="button"
              phx-click="close_deploy"
              class="hl-btn hl-btn-secondary"
            >
              Cancel
            </button>
            <.button
              id="deploy-submit"
              type="submit"
              form="deploy-form"
              label="Deploy"
              class="hl-btn hl-btn-primary"
            />
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  attr :key, :string, required: true
  attr :secret, :boolean, required: true

  defp env_secret_switch(assigns) do
    ~H"""
    <span class="hl-row ml-auto flex-nowrap text-xs text-ink-muted">
      Secret
      <.switch
        id={"deploy-env-secret-#{@key}"}
        checked={@secret}
        label={"#{@key} is secret"}
        phx-click="toggle_env_secret"
        phx-value-key={@key}
      />
    </span>
    """
  end

  # `chosen` has the variables whose switch was moved.
  defp env_secret?(chosen, template, key),
    do: Map.get(chosen, key, Environment.secret_by_default?(template.env_schema, key))

  defp typed_env(env, typed) do
    Map.merge(env, typed || %{}, fn _key, current, posted ->
      OneLineInput.typed(current, posted)
    end)
  end

  defp compact_source(entry) do
    source_name = source_badge(entry.source)
    alt_count = length(Map.get(entry, :alt_sources, []))

    cond do
      alt_count > 0 ->
        "#{source_name} + #{alt_count} more"

      entry.namespace && entry.namespace != "" && entry.namespace != entry.source ->
        "#{source_name} / #{entry.namespace}"

      true ->
        source_name
    end
  end

  defp registry_label(full_ref) do
    case Homelab.Config.registry_for_image(full_ref) do
      "ghcr" -> "GHCR"
      "ecr" -> "ECR"
      "dockerhub" -> "Docker Hub"
      other -> other
    end
  end

  defp filter_by_registry(entries, true = _show_all), do: entries

  defp filter_by_registry(entries, false = _show_all) do
    available_ids = Homelab.Config.available_registry_ids()

    Enum.filter(entries, fn entry ->
      registry_id = Homelab.Config.registry_for_image(entry.full_ref)
      registry_id in available_ids
    end)
  end

  defp filtered_entry_count(entries, show_all) do
    length(filter_by_registry(entries, show_all))
  end

  defp curated_failed_reason({:failed, reason}), do: Exception.format_exit(reason)

  defp sources_failed_title([_one]), do: "A catalog source could not be read"
  defp sources_failed_title(_many), do: "Some catalog sources could not be read"

  defp registries_failed_title([_one]), do: "A registry could not be searched"
  defp registries_failed_title(_many), do: "Some registries could not be searched"

  defp group_by_category(entries) do
    entries
    |> Enum.group_by(fn e ->
      (e.categories || ["Other"])
      |> List.first("Other")
      |> short_category()
    end)
    |> Enum.sort_by(fn {cat, _} -> cat end)
  end

  defp short_category(cat) do
    cat
    |> String.split(" - ")
    |> List.last()
    |> String.trim()
  end

  defp source_badge(source) when is_binary(source) do
    all_drivers = Homelab.Config.registries() ++ Homelab.Config.application_catalogs()

    case Enum.find(all_drivers, fn mod ->
           function_exported?(mod, :driver_id, 0) and mod.driver_id() == source
         end) do
      nil -> source
      mod -> mod.display_name()
    end
  end

  defp source_badge(source), do: to_string(source)

  defp encode_entry(entry) do
    entry
    |> Map.from_struct()
    |> Map.put(:source, to_string(entry.source))
    |> Jason.encode!()
  end

  # Enrichment (inspect the image, scan the repo) runs in this page's own async task, so
  # it ends when the page does and its outcome always reaches `handle_async/3`: the
  # enriched entry, or the `{:exit, reason}` of a crash. Selecting another entry cancels
  # the previous one's.
  defp start_enrichment(socket, %CatalogEntry{} = entry) do
    if connected?(socket) do
      pid = self()

      socket
      |> cancel_async(:enrichment)
      |> assign(:enriching, true)
      |> start_async(:enrichment, fn -> MetadataEnricher.enrich(entry, progress: pid) end)
    else
      assign(socket, :enriching, false)
    end
  end

  # The dialog the enrichment was for has closed or now shows another app, so its result
  # has nowhere to go.
  defp stop_enrichment(socket) do
    socket
    |> cancel_async(:enrichment)
    |> assign(:enriching, false)
  end

  defp apply_enrichment(socket, enriched_entry) do
    template = update_template_from_enrichment(socket.assigns.selected_template, enriched_entry)

    socket
    |> assign(:selected_entry, enriched_entry)
    |> assign(:selected_template, template)
    |> assign(:deploy_form, build_deploy_form(template))
    |> assign(:deploy_env, deploy_env(template, socket.assigns.deploy_env))
    |> assign(:deploy_ports, template.ports || [])
    |> assign(:deploy_volumes, template.volumes || [])
    |> assign(:enriching, false)
  end

  defp enrichment_failure({exception, stacktrace})
       when is_exception(exception) and is_list(stacktrace),
       do: Exception.message(exception)

  defp enrichment_failure(reason), do: inspect(reason)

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
      alt_sources: data["alt_sources"] || [],
      stars: data["stars"] || 0,
      pulls: data["pulls"] || 0,
      official?: data["official?"] || false,
      deprecated?: data["deprecated?"] || false,
      auth_required?: data["auth_required?"] || false
    })
  end

  defp build_deploy_form(template) do
    to_form(%{
      "tenant_id" => "",
      "domain" => "",
      "env" => deploy_env(template)
    })
  end

  # The env values behind the inputs, held in assigns rather than left in the DOM.
  # Revealing a secret, adding or removing a variable and background enrichment all
  # re-render this form, and a value that existed only in the browser would be replaced
  # by the template's default the moment any of them fired. `keep` carries the
  # operator's edits across, for the keys the template still has.
  defp deploy_env(template, keep \\ %{}) do
    defaults =
      (Map.keys(template.default_env || %{}) ++ (template.required_env || []))
      |> Enum.uniq()
      |> Map.new(fn key -> {key, Map.get(template.default_env || %{}, key, "")} end)

    Map.merge(defaults, Map.take(keep, Map.keys(defaults)))
  end

  defp update_template_from_enrichment(template, enriched_entry) do
    existing_volumes = template.volumes || []
    existing_ports = template.ports || []
    existing_default_env = template.default_env || %{}
    existing_required_env = template.required_env || []

    enriched_volumes =
      Enum.map(enriched_entry.required_volumes, fn vol ->
        %{
          "container_path" => vol["path"] || vol["container_path"],
          "description" => vol["description"]
        }
      end)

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

    existing_vol_paths = MapSet.new(existing_volumes, fn v -> v["container_path"] end)

    new_volumes =
      Enum.reject(enriched_volumes, fn v ->
        MapSet.member?(existing_vol_paths, v["container_path"])
      end)

    merged_volumes = existing_volumes ++ new_volumes

    existing_port_internals = MapSet.new(existing_ports, fn p -> p["internal"] end)

    new_ports =
      Enum.reject(enriched_ports, fn p ->
        MapSet.member?(existing_port_internals, p["internal"])
      end)

    merged_ports = existing_ports ++ new_ports

    merged_default_env = Map.merge(enriched_entry.default_env, existing_default_env)

    all_known_keys = MapSet.new(Map.keys(existing_default_env) ++ existing_required_env)
    new_required = Enum.reject(enriched_entry.required_env, &MapSet.member?(all_known_keys, &1))
    merged_required_env = existing_required_env ++ new_required

    struct(template, %{
      volumes: merged_volumes,
      ports: merged_ports,
      default_env: merged_default_env,
      required_env: merged_required_env
    })
  end

  defp get_or_create_template_from_entry(entry) do
    slug = entry_slug(entry)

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

        volumes =
          Enum.map(entry.required_volumes, fn vol ->
            %{"container_path" => vol["path"], "description" => vol["description"]}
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
          ports: ports
        }

        case Catalog.create_app_template(attrs) do
          {:ok, template} -> template
          {:error, _} -> raise "Failed to create template"
        end
    end
  end

  defp entry_slug(entry) do
    base =
      entry.name
      |> String.downcase()
      |> String.replace("/", "-")
      |> String.replace(~r/[^a-z0-9-]/, "-")
      |> String.replace(~r/-+/, "-")
      |> String.trim("-")

    if base == "" or String.length(base) < 2, do: "custom-app", else: base
  end

  # Through `ConfigForm`/`VolumeSpec`, the same normalizers the wizard and the Settings
  # editor use, rather than a third hand-rolled parser.
  #
  # The hand-rolled ones dropped fields the shape carries: ports lost nothing visible
  # but `host_ip`, and volumes lost `type` AND `source` — so a template nominating a host
  # folder (`type: "bind", source: "/mnt/media"`) round-tripped through this form as a
  # bare container path. `VolumeSpec` then inferred `type: "volume"`, validation passed
  # because it was no longer a bind, and the app came up mounting an empty named volume
  # where the operator's media library had been.
  # Merges the posted values onto the rows we already hold, by index, rather than
  # replacing them — a field the form does not render (a description carried in a hidden
  # input, say) must survive a change event rather than be wiped by its absence.
  defp sync_rows(nil, existing), do: existing || []

  defp sync_rows(params, existing) when is_map(params) do
    (existing || [])
    |> Enum.with_index()
    |> Enum.map(fn {row, idx} ->
      case params[to_string(idx)] do
        nil -> row
        posted -> Map.merge(row, posted)
      end
    end)
  end

  defp sync_rows(_params, existing), do: existing || []

  defp parse_port_params(ports_map), do: ConfigForm.parse_ports(ports_map)

  defp parse_volume_params(volumes_map), do: VolumeSpec.parse(volumes_map)

  # The dialog's domain is only read when it is posted, so a domain the provider does not
  # cover is refused by the deploy.
  defp sso_refusal, do: SignInProvider.sso_refusal([])

  defp deploy_access_options do
    [
      {"public", "Reverse proxy — no auth"},
      {"sso_protected", "Reverse proxy — SSO"},
      {"private", "Reverse proxy — private (LAN)"},
      {"host", "Host ports (bind to host)"},
      {"host_network", "Host network (share the host's namespace)"},
      {"service", "Internal only (no external access)"}
    ]
  end

  # `[]` here means "this template declares none", which is NOT the same as "no
  # override": `Access.effective_*` inherits only on nil, so storing [] would win over
  # the template rather than defer to it.
  defp blank_to_nil_list([]), do: nil
  defp blank_to_nil_list(nil), do: nil
  defp blank_to_nil_list(list), do: list

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  defp deploy_docs_link(assigns) do
    entry = assigns.entry
    setup_url = if(entry, do: entry.setup_url, else: nil)
    project_url = if(entry, do: entry.project_url, else: nil)

    has_config =
      length(if(entry, do: entry.required_ports || [], else: [])) > 0 or
        length(if(entry, do: entry.required_volumes || [], else: [])) > 0

    assigns =
      assigns
      |> assign(:setup_url, setup_url)
      |> assign(:project_url, project_url)
      |> assign(:has_config, has_config)

    ~H"""
    <.notice
      :if={!@has_config && (@setup_url || @project_url)}
      id="deploy-docs"
      tone="info"
      icon="hero-book-open"
      title="No ports or volumes auto-detected"
    >
      Check the docs for any setup requirements before deploying.
      <.docs_links setup_url={@setup_url} project_url={@project_url} />
    </.notice>

    <div :if={@has_config && (@setup_url || @project_url)} id="deploy-docs">
      <.docs_links setup_url={@setup_url} project_url={@project_url} />
    </div>
    """
  end

  attr :setup_url, :string, default: nil
  attr :project_url, :string, default: nil

  defp docs_links(assigns) do
    ~H"""
    <span class="mt-2 flex items-center gap-4">
      <a
        :if={@setup_url}
        id="deploy-setup-guide"
        href={@setup_url}
        target="_blank"
        rel="noopener noreferrer"
        class="inline-flex items-center gap-1.5 text-xs font-semibold text-primary-text hover:underline"
      >
        <.icon name="hero-book-open-mini" class="size-3.5" /> Setup guide
        <.icon name="hero-arrow-top-right-on-square-mini" class="size-3" />
      </a>
      <a
        :if={@project_url}
        id="deploy-project-page"
        href={@project_url}
        target="_blank"
        rel="noopener noreferrer"
        class="inline-flex items-center gap-1.5 text-xs font-medium text-ink-muted hover:text-ink"
      >
        <.icon name="hero-code-bracket-mini" class="size-3.5" /> Project page
        <.icon name="hero-arrow-top-right-on-square-mini" class="size-3" />
      </a>
    </span>
    """
  end

  attr :mode, :atom, required: true

  defp exposure_pill(assigns) do
    ~H"""
    <span id="deploy-exposure" class={["hl-tag", exposure_tone(@mode)]}>
      <.icon name={exposure_icon(@mode)} class="size-3" />
      {format_exposure(@mode)}
    </span>
    """
  end

  defp exposure_tone(:sso_protected), do: "hl-success"
  defp exposure_tone(:public), do: "hl-warning"
  defp exposure_tone(:service), do: "hl-info"
  defp exposure_tone(:host), do: "hl-primary"
  defp exposure_tone(_), do: nil

  attr :optional, :boolean, required: true

  defp requirement_tag(assigns) do
    ~H"""
    <span class={["hl-tag ml-auto", !@optional && "hl-warning"]}>
      {if(@optional, do: "optional", else: "required")}
    </span>
    """
  end

  defp optional?(value), do: value == "true" or value == true

  attr :entry, CatalogEntry, required: true

  defp catalog_entry_row(assigns) do
    entry = assigns.entry

    assigns =
      assign(assigns,
        id: "catalog-entry-#{dom_key(Dedup.normalize_name(entry))}",
        pullable: Homelab.Config.image_pullable?(entry.full_ref),
        registry: registry_label(entry.full_ref),
        alt_sources: Map.get(entry, :alt_sources, [])
      )

    ~H"""
    <button
      id={@id}
      type="button"
      class="hl-item w-full cursor-pointer text-left"
      phx-click="select_entry"
      phx-value-entry={encode_entry(@entry)}
    >
      <span class="hl-item-status hl-ink-faint" aria-hidden="true">
        <img :if={@entry.logo_url} src={@entry.logo_url} alt="" class="size-5 object-contain" />
        <.icon :if={!@entry.logo_url} name={app_icon(@entry.name)} class="hl-icon size-5" />
      </span>
      <span class="hl-item-text">
        <span class="hl-item-title block">
          {@entry.name}
          <span :if={!@pullable} id={"#{@id}-locked"} class="hl-tag hl-warning ml-2">
            <.icon name="hero-lock-closed-mini" class="size-3.5" />{@registry} not configured
          </span>
          <span
            :if={@pullable && @registry != "Docker Hub"}
            id={"#{@id}-registry"}
            class="hl-tag ml-2"
          >
            {@registry}
          </span>
        </span>
        <span class="hl-item-sub block">
          {@entry.description || "No description available"}
        </span>
      </span>
      <span
        id={"#{@id}-source"}
        class="hl-mono w-60 flex-none truncate text-ink-subtle"
        title={
          @alt_sources != [] &&
            Enum.map_join(@alt_sources, ", ", &(&1[:source] || &1["source"]))
        }
      >
        {compact_source(@entry)}
      </span>
      <span id={"#{@id}-counts"} class="hl-item-meta w-[220px]">
        {port_volume_counts(@entry)}
      </span>
    </button>
    """
  end

  attr :id, :string, required: true
  attr :entry, CatalogEntry, required: true

  defp search_result_row(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      class="hl-item w-full cursor-pointer text-left"
      phx-click="select_entry"
      phx-value-entry={encode_entry(@entry)}
    >
      <span class="hl-item-text">
        <span class="hl-item-title block">
          {@entry.name}
          <span id={"#{@id}-source"} class="hl-tag ml-2">{source_badge(@entry.source)}</span>
        </span>
        <span class="hl-item-sub block">{@entry.description || "No description"}</span>
      </span>
      <span id={"#{@id}-namespace"} class="hl-mono w-60 flex-none truncate text-ink-subtle">
        {@entry.namespace}
      </span>
      <span id={"#{@id}-popularity"} class="hl-item-meta hl-row w-[180px] justify-end gap-3">
        <span :if={@entry.stars > 0} class="inline-flex items-center gap-1">
          <.icon name="hero-star-mini" class="size-3.5" />{@entry.stars}
        </span>
        <span :if={@entry.pulls > 0} class="inline-flex items-center gap-1">
          <.icon name="hero-arrow-down-tray-mini" class="size-3.5" />{@entry.pulls}
        </span>
      </span>
      <.icon name="hero-chevron-right" class="hl-icon size-5 flex-none text-ink-faint" />
    </button>
    """
  end

  defp port_volume_counts(entry) do
    [
      count_label(length(entry.required_ports), "port"),
      count_label(length(entry.required_volumes), "volume")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp count_label(0, _noun), do: nil
  defp count_label(1, noun), do: "1 #{noun}"
  defp count_label(count, noun), do: "#{count} #{noun}s"

  defp apps_label(1), do: "1 app"
  defp apps_label(count), do: "#{count} apps"

  # A DOM id fragment that keeps two different keys apart: letters and digits stay,
  # every other character becomes its hex code point.
  defp dom_key(text) do
    text
    |> String.downcase()
    |> String.to_charlist()
    |> Enum.map_join(fn
      c when c in ?a..?z or c in ?0..?9 -> <<c>>
      c -> "-#{Integer.to_string(c, 16)}-"
    end)
  end

  defp exposure_icon(:private), do: "hero-lock-closed-mini"
  defp exposure_icon(:sso_protected), do: "hero-shield-check-mini"
  defp exposure_icon(:public), do: "hero-globe-alt-mini"
  defp exposure_icon(:service), do: "hero-server-stack-mini"
  defp exposure_icon(:host), do: "hero-server-stack-mini"
  defp exposure_icon(_), do: "hero-question-mark-circle-mini"

  defp format_exposure(:sso_protected), do: "SSO"
  defp format_exposure(:private), do: "Private"
  defp format_exposure(:public), do: "Public"
  defp format_exposure(:service), do: "Internal"
  defp format_exposure(:host), do: "Host ports"
  defp format_exposure(mode), do: to_string(mode)

  @app_icons %{
    "nextcloud" => "hero-cloud",
    "immich" => "hero-photo",
    "jellyfin" => "hero-film",
    "vaultwarden" => "hero-key",
    "gitea" => "hero-code-bracket",
    "uptime-kuma" => "hero-chart-bar",
    "paperless-ngx" => "hero-document-text",
    "mealie" => "hero-cake",
    "wireguard" => "hero-shield-check",
    "freshrss" => "hero-rss"
  }

  # Keyed by slug. Called with a template's slug and with a catalog entry's display name
  # ("Uptime Kuma"), so both are slugified the same way before the lookup.
  defp app_icon(name) when is_binary(name), do: Map.get(@app_icons, slugify(name), "hero-cube")
  defp app_icon(nil), do: "hero-cube"

  defp humanize_env(env_var) do
    env_var
    |> String.downcase()
    |> String.replace("_", " ")
  end
end
