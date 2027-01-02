defmodule HomelabWeb.Topology do
  @moduledoc """
  Visual infrastructure topology component rendering services as a
  three-column layout: Gateway | Services | Infrastructure.

  Two rendering modes:
  - `topology/1` — readonly view with status indicators and click-to-navigate
  - `topology_editor/1` — editable view with searchable dropdowns and add/remove actions
  """
  use Phoenix.Component

  import HomelabWeb.CoreComponents, only: [icon: 1]
  import HomelabWeb.DesignComponents, only: [tile: 1]

  alias Homelab.Deployments.Access

  # ============================================================
  # Readonly topology
  # ============================================================

  attr :id, :string, default: nil
  attr :nodes, :list, required: true
  attr :edges, :list, default: []
  attr :highlight, :string, default: nil

  def topology(assigns) do
    grouped = group_nodes(assigns.nodes)
    assigns = assign(assigns, :grouped, grouped)

    ~H"""
    <div id={@id} class="grid grid-cols-1 lg:grid-cols-3 gap-6 items-start">
      <.topology_column
        id={@id}
        label="Gateway"
        nodes={@grouped.gateway}
        edges={@edges}
        highlight={@highlight}
        mode={:readonly}
      />
      <.topology_column
        id={@id}
        label="Services"
        nodes={@grouped.services}
        edges={@edges}
        highlight={@highlight}
        mode={:readonly}
      />
      <.topology_column
        id={@id}
        label="Infrastructure"
        nodes={@grouped.infra}
        edges={@edges}
        highlight={@highlight}
        mode={:readonly}
      />
    </div>
    """
  end

  # ============================================================
  # Editable topology
  # ============================================================

  attr :nodes, :list, required: true
  attr :edges, :list, default: []
  attr :on_change, :string, default: "topology_change"
  attr :on_add, :string, default: "topology_add"
  attr :on_remove, :string, default: "topology_remove"

  def topology_editor(assigns) do
    grouped = group_nodes(assigns.nodes)
    assigns = assign(assigns, :grouped, grouped)

    ~H"""
    <div class="grid grid-cols-1 lg:grid-cols-3 gap-6 items-start">
      <.topology_column
        label="Gateway"
        nodes={@grouped.gateway}
        edges={@edges}
        mode={:editable}
        on_change={@on_change}
        on_add={@on_add}
        on_remove={@on_remove}
        add_label="Add gateway"
      />
      <.topology_column
        label="Services"
        nodes={@grouped.services}
        edges={@edges}
        mode={:editable}
        on_change={@on_change}
        on_add={@on_add}
        on_remove={@on_remove}
        add_label="Add service"
      />
      <.topology_column
        label="Infrastructure"
        nodes={@grouped.infra}
        edges={@edges}
        mode={:editable}
        on_change={@on_change}
        on_add={@on_add}
        on_remove={@on_remove}
        add_label="Add database / cache"
      />
    </div>
    """
  end

  # ============================================================
  # Column
  # ============================================================

  attr :id, :string, default: nil, doc: "the topology's id; columns and nodes are named under it"
  attr :label, :string, required: true
  attr :nodes, :list, required: true
  attr :edges, :list, default: []
  attr :highlight, :string, default: nil
  attr :mode, :atom, required: true
  attr :on_change, :string, default: nil
  attr :on_add, :string, default: nil
  attr :on_remove, :string, default: nil
  attr :add_label, :string, default: "Add"

  defp topology_column(assigns) do
    key = String.downcase(assigns.label)
    assigns = assign(assigns, key: key, column_id: assigns.id && "#{assigns.id}-#{key}")

    ~H"""
    <section id={@column_id} class="flex flex-col gap-3 min-w-0">
      <div class="flex items-center justify-between">
        <span class="hl-caps">{@label}</span>
        <span class="hl-subtle">{length(@nodes)}</span>
      </div>

      <p
        :if={@nodes == []}
        id={@column_id && "#{@column_id}-empty"}
        class="hl-subtle rounded-[var(--radius-md)] border border-dashed border-[color:var(--line)] px-4 py-6 text-center"
      >
        No {@key}
      </p>

      <.topology_node
        :for={node <- @nodes}
        id={@id && "#{@id}-node-#{node.id}"}
        node={node}
        highlight={@highlight}
        mode={@mode}
        on_change={@on_change}
        on_remove={@on_remove}
        edges={Enum.filter(@edges, fn e -> e.from == node.id or e.to == node.id end)}
      />

      <button
        :if={@mode == :editable}
        type="button"
        phx-click={@on_add}
        phx-value-column={@key}
        class="hl-btn hl-btn-secondary w-full justify-center border-dashed"
      >
        <.icon name="hero-plus-mini" class="size-4" />{@add_label}
      </button>
    </section>
    """
  end

  # ============================================================
  # Node card
  # ============================================================

  attr :id, :string, default: nil
  attr :node, :map, required: true
  attr :highlight, :string, default: nil
  attr :mode, :atom, required: true
  attr :on_change, :string, default: nil
  attr :on_remove, :string, default: nil
  attr :edges, :list, default: []

  defp topology_node(assigns) do
    faded? = assigns.highlight != nil and assigns.highlight != assigns.node.id
    navigates? = assigns.node[:navigate] != nil and assigns.mode == :readonly
    assigns = assign(assigns, faded?: faded?, navigates?: navigates?)

    ~H"""
    <article
      id={@id}
      class={[
        "hl-card border-l-4 transition-opacity",
        type_border_color(@node.type),
        @faded? && "opacity-40 hover:opacity-100"
      ]}
    >
      <div
        class={[
          "flex items-center gap-3 px-4 py-3",
          @navigates? && "cursor-pointer transition-colors hover:bg-[var(--wash)]"
        ]}
        phx-click={@navigates? && "navigate"}
        phx-value-to={@navigates? && @node.navigate}
      >
        <.tile icon={@node.icon} tone={type_tone(@node.type)} />
        <div class="flex-1 min-w-0">
          <div class="flex items-center gap-1.5 min-w-0">
            <span class="truncate font-semibold text-[color:var(--ink)]">{@node.label}</span>
            <span :if={@node[:badge]} class="hl-tag">{@node.badge}</span>
          </div>
          <div :if={@node[:subtitle]} class="hl-mono hl-subtle truncate">{@node.subtitle}</div>
        </div>
        <.status_dot :if={@node[:status]} status={@node.status} />
        <button
          :if={@mode == :editable}
          type="button"
          phx-click={@on_remove}
          phx-value-node-id={@node.id}
          aria-label={"Remove #{@node.label}"}
          class="hl-btn hl-btn-sm hl-btn-icon"
        >
          <.icon name="hero-x-mark-mini" class="size-4" />
        </button>
      </div>

      <div
        :for={prop <- @node[:properties] || []}
        class="flex items-center justify-between gap-3 border-t border-[color:var(--line)] px-4 py-2"
      >
        <span class="hl-subtle">{prop.label}</span>
        <%= if @mode == :editable && prop[:editable] && prop[:options] do %>
          <.property_select node_id={@node.id} prop={prop} on_change={@on_change} />
        <% else %>
          <span class="hl-subtle text-[color:var(--ink-muted)]">{prop[:display] || prop.value}</span>
        <% end %>
      </div>

      <div
        :if={@edges != []}
        class="flex flex-wrap gap-x-4 gap-y-1 border-t border-[color:var(--line)] bg-[var(--base-200)] px-4 py-2"
      >
        <span :for={edge <- @edges} class="hl-subtle">{edge[:label] || "connected"}</span>
      </div>
    </article>
    """
  end

  # ============================================================
  # Property select (editable mode)
  # ============================================================

  attr :node_id, :string, required: true
  attr :prop, :map, required: true
  attr :on_change, :string, required: true

  defp property_select(assigns) do
    ~H"""
    <div
      id={"select-#{@node_id}-#{@prop.key}"}
      phx-hook=".SearchSelect"
      phx-update="ignore"
      class="relative"
      data-node-id={@node_id}
      data-prop-key={@prop.key}
      data-event={@on_change}
    >
      <button
        type="button"
        class="search-select-trigger hl-btn hl-btn-sm hl-btn-secondary"
      >
        <span class="search-select-value">
          {@prop[:display] || display_option(@prop.options, @prop.value)}
        </span>
        <.icon name="hero-chevron-up-down-mini" class="size-3.5" />
      </button>
      <div class="search-select-dropdown hidden absolute right-0 top-full mt-1 z-50 w-48 overflow-hidden rounded-[var(--radius-md)] border border-[color:var(--line-strong)] bg-[var(--base-100)] shadow-[var(--shadow-overlay)]">
        <input
          type="text"
          placeholder="Search..."
          class="search-select-input w-full border-0 border-b border-[color:var(--line)] bg-transparent px-3 py-2 text-xs text-[color:var(--ink)] focus:outline-none focus:ring-0"
        />
        <%!-- The selection is `aria-selected`, which the hook moves on a pick: this element
              is `phx-update="ignore"`, so the server's re-render never reaches it. --%>
        <div class="search-select-list max-h-40 overflow-y-auto py-1" role="listbox">
          <button
            :for={{label, value} <- @prop.options}
            type="button"
            role="option"
            aria-selected={to_string(value == @prop.value)}
            data-value={value}
            disabled={@prop[:refused][value] != nil and value != @prop.value}
            class="search-select-option w-full cursor-pointer px-3 py-1.5 text-left text-xs text-[color:var(--ink-muted)] transition-colors hover:bg-[var(--wash)] disabled:cursor-default disabled:hover:bg-transparent aria-selected:font-semibold aria-selected:text-[color:var(--primary-text)]"
          >
            {label}
          </button>
          <p :for={{_value, why} <- @prop[:refused] || %{}} class="hl-help px-3 py-1.5 text-xs">
            {why}
          </p>
        </div>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".SearchSelect">
      export default {
        mounted() {
          const el = this.el
          const trigger = el.querySelector('.search-select-trigger')
          const dropdown = el.querySelector('.search-select-dropdown')
          const input = el.querySelector('.search-select-input')
          const valueDisplay = el.querySelector('.search-select-value')
          const options = el.querySelectorAll('.search-select-option')

          let open = false

          const toggle = () => {
            open = !open
            dropdown.classList.toggle('hidden', !open)
            if (open) { input.value = ''; filterOptions(''); input.focus() }
          }

          const close = () => {
            open = false
            dropdown.classList.add('hidden')
          }

          const filterOptions = (q) => {
            const lower = q.toLowerCase()
            options.forEach(opt => {
              opt.style.display = opt.textContent.toLowerCase().includes(lower) ? '' : 'none'
            })
          }

          trigger.addEventListener('click', (e) => { e.stopPropagation(); toggle() })
          input.addEventListener('input', (e) => filterOptions(e.target.value))
          input.addEventListener('keydown', (e) => { if (e.key === 'Escape') close() })

          options.forEach(opt => {
            opt.addEventListener('click', (e) => {
              e.stopPropagation()
              const value = opt.dataset.value
              valueDisplay.textContent = opt.textContent.trim()
              options.forEach(o => o.setAttribute('aria-selected', String(o === opt)))
              close()
              this.pushEvent(el.dataset.event, {
                node_id: el.dataset.nodeId,
                key: el.dataset.propKey,
                value: value
              })
            })
          })

          document.addEventListener('click', (e) => {
            if (!el.contains(e.target)) close()
          })
        }
      }
    </script>
    """
  end

  # ============================================================
  # Status dot
  # ============================================================

  attr :status, :atom, required: true

  defp status_dot(assigns) do
    ~H"""
    <span class="flex flex-none items-center gap-1.5">
      <span class={["hl-dot", status_color(@status)]}></span>
      <span class="hl-subtle">{status_label(@status)}</span>
    </span>
    """
  end

  # ============================================================
  # Data conversion helpers
  # ============================================================

  @doc """
  Builds topology nodes and edges from deploy wizard assigns.
  """
  def from_wizard_state(assigns) do
    template = assigns[:selected_template]
    compose_services = assigns[:compose_services] || []
    domain = assigns[:domain] || ""
    exposure = assigns[:exposure_mode] || "public"
    ports = assigns[:ports] || []

    nodes = []
    edges = []

    {nodes, edges} =
      if domain != "" do
        gateway = %{
          id: "gateway",
          label: "Traefik",
          type: :gateway,
          status: nil,
          icon: "hero-shield-check",
          subtitle: domain,
          badge: "Gateway",
          properties: [
            %{key: "domain", label: "Domain", value: domain, icon: "hero-globe-alt-mini"},
            %{
              key: "exposure",
              label: "Exposure",
              value: exposure,
              display: format_exposure(exposure),
              editable: true,
              icon: "hero-lock-closed-mini",
              refused: refused_exposures(assigns[:sso_refusal]),
              options: [
                {"Public", "public"},
                {"SSO Protected", "sso_protected"},
                {"LAN only", "private"},
                {"Service", "service"}
              ]
            },
            %{key: "ssl", label: "SSL", value: "Let's Encrypt", icon: "hero-shield-check-mini"}
          ]
        }

        {[gateway | nodes], edges}
      else
        {nodes, edges}
      end

    {nodes, edges} =
      if template do
        web_ports = Enum.filter(ports, fn p -> p["role"] == "web" end)
        _db_ports = Enum.filter(ports, fn p -> p["role"] == "database" end)
        port_summary = Enum.map_join(ports, ", ", fn p -> "#{p["internal"]}" end)

        app = %{
          id: "app-#{template.slug || "main"}",
          label: template.name || "Application",
          type: :service,
          status: nil,
          icon: "hero-cube",
          subtitle: template.image,
          badge: if(web_ports != [], do: "Web", else: "App"),
          properties: [
            %{
              key: "image",
              label: "Image",
              value: image_short(template.image),
              icon: "hero-cube-mini"
            },
            %{
              key: "ports",
              label: "Ports",
              value: if(port_summary != "", do: port_summary, else: "None"),
              icon: "hero-signal-mini"
            }
          ]
        }

        app_edges =
          if domain != "" do
            [%{from: "gateway", to: app.id, label: "HTTPS :443"}]
          else
            []
          end

        {nodes ++ [app], edges ++ app_edges}
      else
        {nodes, edges}
      end

    {nodes, edges} =
      Enum.reduce(compose_services, {nodes, edges}, fn svc, {n, e} ->
        svc_type = classify_image(svc[:image] || svc.image)
        svc_id = "svc-#{svc[:name] || svc.name}"

        svc_ports = svc[:ports] || []
        port_str = Enum.map_join(svc_ports, ", ", fn p -> "#{p["internal"]}" end)

        node = %{
          id: svc_id,
          label: svc[:name] || svc.name,
          type: svc_type,
          status: nil,
          icon: type_icon(svc_type),
          subtitle: svc[:image] || svc.image,
          badge: type_badge(svc_type),
          properties:
            [
              %{
                key: "image",
                label: "Image",
                value: image_short(svc[:image] || svc.image),
                icon: "hero-cube-mini"
              }
            ] ++
              if(port_str != "",
                do: [%{key: "ports", label: "Ports", value: port_str, icon: "hero-signal-mini"}],
                else: []
              )
        }

        deps = svc[:depends_on] || []

        dep_edges =
          Enum.map(deps, fn dep -> %{from: svc_id, to: "svc-#{dep}", label: "depends"} end)

        main_app_id = if template, do: "app-#{template.slug || "main"}", else: nil

        infra_edge =
          if main_app_id && svc_type in [:database, :cache] do
            [%{from: main_app_id, to: svc_id, label: type_badge(svc_type)}]
          else
            []
          end

        {n ++ [node], e ++ dep_edges ++ infra_edge}
      end)

    %{nodes: nodes, edges: edges}
  end

  @doc """
  Builds topology from a deployment and its tenant siblings.
  """
  def from_deployment(deployment, siblings) do
    all = [deployment | Enum.reject(siblings, &(&1.id == deployment.id))]
    nodes = Enum.map(all, &deployment_to_node/1)

    routed = Enum.filter(all, fn d -> d.domain && d.domain != "" end)

    # The gateway has no health of its own to report, so its node carries no status.
    gateway_nodes =
      if routed != [] do
        [
          %{
            id: "gateway",
            label: "Traefik",
            type: :gateway,
            status: nil,
            icon: "hero-shield-check",
            subtitle: Enum.map_join(routed, ", ", & &1.domain),
            badge: "Gateway",
            properties: [
              %{
                key: "routing",
                label: "Routing",
                value: route_count(length(routed)),
                icon: "hero-arrows-right-left-mini"
              }
            ]
          }
        ]
      else
        []
      end

    edges =
      all
      |> Enum.filter(fn d -> d.domain && d.domain != "" end)
      |> Enum.map(fn d ->
        %{from: "gateway", to: "dep-#{d.id}", label: d.domain}
      end)

    dep_edges =
      all
      |> Enum.flat_map(fn d ->
        (d.app_template.depends_on || [])
        |> Enum.map(fn dep_slug ->
          target = Enum.find(all, fn s -> s.app_template.slug == dep_slug end)

          if target,
            do: %{from: "dep-#{d.id}", to: "dep-#{target.id}", label: "depends"},
            else: nil
        end)
        |> Enum.reject(&is_nil/1)
      end)

    %{nodes: gateway_nodes ++ nodes, edges: edges ++ dep_edges, highlight: "dep-#{deployment.id}"}
  end

  @doc """
  Builds topology from all deployments in a tenant.
  """
  def from_tenant(deployments) do
    nodes = Enum.map(deployments, &deployment_to_node/1)

    has_domain? = Enum.any?(deployments, fn d -> d.domain && d.domain != "" end)

    gateway_nodes =
      if has_domain? do
        domain_count = Enum.count(deployments, fn d -> d.domain && d.domain != "" end)

        # The gateway has no health of its own to report, so its node carries no status.
        [
          %{
            id: "gateway",
            label: "Traefik",
            type: :gateway,
            status: nil,
            icon: "hero-shield-check",
            subtitle: "Reverse proxy",
            badge: "Gateway",
            properties: [
              %{
                key: "routes",
                label: "Routes",
                value: "#{domain_count}",
                icon: "hero-arrows-right-left-mini"
              }
            ]
          }
        ]
      else
        []
      end

    edges =
      deployments
      |> Enum.filter(fn d -> d.domain && d.domain != "" end)
      |> Enum.map(fn d ->
        %{from: "gateway", to: "dep-#{d.id}", label: d.domain}
      end)

    dep_edges =
      deployments
      |> Enum.flat_map(fn d ->
        (d.app_template.depends_on || [])
        |> Enum.map(fn dep_slug ->
          target = Enum.find(deployments, fn s -> s.app_template.slug == dep_slug end)

          if target,
            do: %{from: "dep-#{d.id}", to: "dep-#{target.id}", label: "depends"},
            else: nil
        end)
        |> Enum.reject(&is_nil/1)
      end)

    %{nodes: gateway_nodes ++ nodes, edges: edges ++ dep_edges}
  end

  # ============================================================
  # Classification
  # ============================================================

  @gateway_patterns ~w(traefik nginx caddy haproxy envoy)
  @database_patterns ~w(postgres mysql mariadb mongo cockroach sqlite)
  @cache_patterns ~w(redis memcached valkey dragonfly keydb)
  @storage_patterns ~w(minio rustfs seaweedfs garage lakeFS)

  @doc """
  Classifies a Docker image into a node type based on image name patterns.
  """
  def classify_image(nil), do: :service
  def classify_image(""), do: :service

  def classify_image(image) do
    lower = String.downcase(image)

    cond do
      Enum.any?(@gateway_patterns, &String.contains?(lower, &1)) -> :gateway
      Enum.any?(@database_patterns, &String.contains?(lower, &1)) -> :database
      Enum.any?(@cache_patterns, &String.contains?(lower, &1)) -> :cache
      Enum.any?(@storage_patterns, &String.contains?(lower, &1)) -> :storage
      true -> :service
    end
  end

  # ============================================================
  # Internal helpers
  # ============================================================

  defp group_nodes(nodes) do
    gateway = Enum.filter(nodes, fn n -> n.type == :gateway end)
    infra = Enum.filter(nodes, fn n -> n.type in [:database, :cache, :storage] end)

    services =
      Enum.filter(nodes, fn n -> n.type not in [:gateway, :database, :cache, :storage] end)

    %{gateway: gateway, services: services, infra: infra}
  end

  # Read through `Access`, not off the template.
  #
  # Both of these decide what the node IS, not just what it is labelled: the image picks
  # `classify_image/1`'s type, and the port roles promote a node to `:database` and give
  # it its "Web" badge. `image_override` and `ports_override` are what a version bump and
  # the Ports tab write, so a template read draws the topology of a deployment that is
  # not running — a Postgres-by-override sitting in Services rather than Infrastructure,
  # with the old image printed under it.
  defp deployment_to_node(d) do
    image = Access.effective_image(d)
    node_type = classify_image(image)
    ports = Access.effective_ports(d) || []
    port_roles = ports |> Enum.map(fn p -> p["role"] end) |> Enum.filter(& &1) |> Enum.uniq()
    has_web? = "web" in port_roles

    node_type =
      cond do
        "database" in port_roles -> :database
        node_type != :service -> node_type
        true -> :service
      end

    # The image is the node's subtitle and the domain labels its gateway edge, so the
    # only property row is the exposure.
    props =
      case Access.effective_exposure(d) do
        nil ->
          []

        exposure ->
          [
            %{
              key: "exposure",
              label: "Exposure",
              value: format_exposure(to_string(exposure)),
              icon: "hero-lock-closed-mini"
            }
          ]
      end

    %{
      id: "dep-#{d.id}",
      label: d.app_template.name,
      type: node_type,
      status: map_status(d.status),
      icon: type_icon(node_type),
      subtitle: image,
      badge: if(has_web?, do: "Web", else: type_badge(node_type)),
      properties: props,
      navigate: "/deployments/#{d.id}"
    }
  end

  defp map_status(:running), do: :active
  defp map_status(:pending), do: :pending
  defp map_status(:deploying), do: :deploying
  defp map_status(:stopped), do: :stopped
  defp map_status(:failed), do: :failed
  defp map_status(:removing), do: :removing
  defp map_status(_), do: nil

  # The dot is `currentColor`, so its colour is the text colour. The tones are the ones
  # the deployment page's own status pill gives each status.
  defp status_color(:active), do: "text-[color:var(--success)]"
  defp status_color(:pending), do: "text-[color:var(--warning)]"
  defp status_color(:deploying), do: "text-[color:var(--info)]"
  defp status_color(:failed), do: "text-[color:var(--error)]"
  defp status_color(:removing), do: "text-[color:var(--error)]"
  defp status_color(_), do: "text-[color:var(--ink-faint)]"

  defp status_label(:active), do: "Active"
  defp status_label(:pending), do: "Pending"
  defp status_label(:deploying), do: "Deploying"
  defp status_label(:failed), do: "Failed"
  defp status_label(:stopped), do: "Stopped"
  defp status_label(:removing), do: "Removing"
  defp status_label(status), do: status |> to_string() |> String.capitalize()

  # Each column has one accent: the gateway info, services primary, infrastructure warning.
  defp type_border_color(:gateway), do: "border-l-[color:var(--info)]"
  defp type_border_color(:service), do: "border-l-[color:var(--primary)]"

  defp type_border_color(type) when type in [:database, :cache, :storage],
    do: "border-l-[color:var(--warning)]"

  defp type_border_color(_), do: "border-l-[color:var(--line-strong)]"

  defp type_tone(:gateway), do: "info"
  defp type_tone(:service), do: "primary"
  defp type_tone(type) when type in [:database, :cache, :storage], do: "warning"
  defp type_tone(_), do: nil

  defp type_icon(:gateway), do: "hero-shield-check"
  defp type_icon(:service), do: "hero-cube"
  defp type_icon(:database), do: "hero-circle-stack"
  defp type_icon(:cache), do: "hero-bolt"
  defp type_icon(:storage), do: "hero-archive-box"
  defp type_icon(_), do: "hero-cog-6-tooth"

  defp type_badge(:gateway), do: "Gateway"
  defp type_badge(:service), do: "App"
  defp type_badge(:database), do: "Database"
  defp type_badge(:cache), do: "Cache"
  defp type_badge(:storage), do: "Storage"
  defp type_badge(_), do: "Service"

  defp format_exposure("public"), do: "Public"
  defp format_exposure("sso_protected"), do: "SSO Protected"
  defp format_exposure("private"), do: "LAN only"
  defp format_exposure("service"), do: "Service"
  defp format_exposure("host"), do: "Host ports"
  defp format_exposure("host_network"), do: "Host network"
  defp format_exposure(other), do: to_string(other)

  # The choices that can't be picked, each with why.
  defp refused_exposures(nil), do: %{}
  defp refused_exposures(why_no_sso), do: %{"sso_protected" => why_no_sso}

  defp route_count(1), do: "1 route"
  defp route_count(n), do: "#{n} routes"

  defp image_short(nil), do: ""

  defp image_short(image) do
    image
    |> String.split("/")
    |> List.last()
    |> then(fn name ->
      case String.split(name, ":") do
        [n, tag] -> "#{n}:#{tag}"
        [n] -> n
        _ -> name
      end
    end)
  end

  defp display_option(options, current_value) do
    case Enum.find(options, fn {_label, val} -> val == current_value end) do
      {label, _} -> label
      nil -> current_value || "—"
    end
  end
end
