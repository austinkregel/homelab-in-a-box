defmodule HomelabWeb.ContainersLive do
  @moduledoc """
  Every container on the daemon — including the ones this app does not manage.

  Nothing else in the UI shows these. Both orchestrator drivers list services with a
  server-side `label=homelab.managed=true` filter, so an unmanaged container is not
  merely unlisted, it is *invisible*: it cannot appear in a stale cache or a slow refresh
  because the daemon never sent it. The only unfiltered read in the codebase is the
  adoption scan, and that one narrows again to `in_scope` before it reaches a screen.

  That second narrowing is what this page exists for. `discover_in_scope/0` keeps only
  containers with a bind under the adoption root, which is the right filter for *what
  should I import* and the wrong one for *what is running on my box*. A container with
  no in-root bind — a named-volume-only stack, something started by hand, a stray
  `docker run` — is unmanaged, invisible, and holding ports and disk. It shows up here.

  Scope is shown, not enforced: out-of-scope containers are listed and labelled, with
  the reason they were skipped, rather than filtered out again one layer further down.

  ## Three states, not two

  `managed` and `unmanaged` do not partition the daemon, because the plane's own
  containers are neither. They carry no `homelab.managed` label — that label is an
  ownership claim the reconciler acts on, and the app, its two Postgres containers
  and its Traefik have no deployment row for it to match, so claiming them would
  sever their routes and then reap the app's own database. Classified on the label
  alone they landed under *unmanaged*, which is the page's word for a foreign
  container holding ports and disk.

  So `AdoptionPolicy.own_infrastructure?/2` supplies a third state, and the plane
  reports itself as itself.
  """

  use HomelabWeb, :live_view

  alias Homelab.Deployments.{AdoptionDiscovery, AdoptionPolicy}
  alias Homelab.Tenants

  @tabs ~w(unmanaged managed system all)

  defp tabs, do: @tabs

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Containers")
      |> assign(:tenants, Tenants.list_active_tenants())
      |> assign(:active_tab, "unmanaged")
      |> assign(:expanded, nil)
      |> assign(:loading, true)
      |> assign(:containers, [])
      |> assign(:error, nil)

    # The scan inspects every container one by one, so it is far too slow for mount.
    # Render the shell first and fill it in.
    if connected?(socket), do: send(self(), :scan)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @tabs, do: params["tab"], else: "unmanaged"
    {:noreply, assign(socket, :active_tab, tab)}
  end

  @impl true
  def handle_info(:scan, socket) do
    {:noreply, scan(socket)}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) when tab in @tabs do
    {:noreply,
     socket
     |> assign(:active_tab, tab)
     |> assign(:expanded, nil)
     |> push_patch(to: ~p"/containers?tab=#{tab}")}
  end

  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> assign(:loading, true) |> assign(:expanded, nil) |> scan()}
  end

  def handle_event("toggle", %{"id" => id}, socket) do
    {:noreply, assign(socket, :expanded, if(socket.assigns.expanded == id, do: nil, else: id))}
  end

  defp scan(socket) do
    case safe_discover() do
      {:ok, containers} ->
        socket
        |> assign(:containers, Enum.sort_by(containers, &String.downcase(&1.name)))
        |> assign(:loading, false)
        |> assign(:error, nil)

      {:error, reason} ->
        socket
        |> assign(:containers, [])
        |> assign(:loading, false)
        |> assign(:error, reason)
    end
  end

  # `discover/0` talks to the daemon on every call. An unreachable socket should read as
  # "Docker is unreachable", not a crashed LiveView that takes the sidebar with it — and
  # `with` in `discover/0` passes a `{:error, _}` straight through, so both the returned
  # failure and an outright raise have to land somewhere.
  defp safe_discover do
    case AdoptionDiscovery.discover() do
      {:ok, containers} -> {:ok, containers}
      {:error, reason} -> {:error, "the Docker daemon refused the request: #{inspect(reason)}"}
      other -> {:error, "the Docker daemon answered with #{inspect(other)}"}
    end
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, "the Docker daemon did not answer (#{inspect(reason)})"}
  end

  # --- derived views -------------------------------------------------------

  defp visible(containers, "unmanaged"),
    do: Enum.reject(containers, &(&1.managed or &1.system))

  defp visible(containers, "managed"), do: Enum.filter(containers, & &1.managed)
  defp visible(containers, "system"), do: Enum.filter(containers, & &1.system)
  defp visible(containers, _all), do: containers

  defp count(containers, tab), do: containers |> visible(tab) |> length()

  # Why the adoption scan would skip this container. Only meaningful for unmanaged ones —
  # a managed container is out of scope because we already own it, and a system one
  # because it IS us. Neither is a reason worth printing next to it.
  defp skip_reason(%{managed: true}), do: nil
  defp skip_reason(%{system: true}), do: nil
  defp skip_reason(%{in_scope: true}), do: nil

  defp skip_reason(container) do
    if Enum.any?(container.mounts, &(&1.type == "bind")) do
      case AdoptionPolicy.fetch_adoption_root() do
        {:ok, root} -> "No folder mount under #{root}"
        {:error, :adoption_root_unconfigured} -> "The adoption root is not set"
      end
    else
      "No folder mounts at all — named volumes only"
    end
  end

  # The badge says which part of the plane this is, falling back to the bare state for
  # a container provisioned before the role label existed.
  defp system_role(%{system_role: role}) when is_binary(role), do: role
  defp system_role(_container), do: "system"

  # The row's status: its tone and the state word that labels the icon. Exited, created and
  # anything unrecognised are drawn as an empty ring; the word tells them apart.
  defp status("running"), do: {"success", "Running"}
  defp status("created"), do: {"info", "Created"}
  defp status("restarting"), do: {"warning", "Restarting"}
  defp status("paused"), do: {"warning", "Paused"}
  defp status(nil), do: {"faint", "Unknown"}
  defp status(state), do: {"faint", String.capitalize(state)}

  defp status_glyph("success"), do: "hero-check-circle-mini"
  defp status_glyph("warning"), do: "hero-exclamation-circle-mini"
  defp status_glyph(_ring), do: :ring

  defp count_state(containers, state), do: Enum.count(containers, &(&1.state == state))

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  defp short_id(nil), do: "—"
  defp short_id(id), do: String.slice(id, 0, 12)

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
      <.page_header id="containers-header" title="Containers">
        <:fact :if={loaded?(@loading, @error)}>
          <span id="containers-total">{plural(length(@containers), "container")}</span>
        </:fact>
        <:fact :if={loaded?(@loading, @error)}>
          <.state id="containers-running" tone="success">
            {count_state(@containers, "running")} running
          </.state>
        </:fact>
        <:fact :if={loaded?(@loading, @error)}>
          <span id="containers-stopped" class="hl-state hl-ink-faint">
            {count_state(@containers, "exited")} stopped
          </span>
        </:fact>
        <:actions>
          <button
            id="containers-rescan"
            type="button"
            class="hl-btn hl-btn-secondary"
            phx-click="refresh"
            disabled={@loading}
          >
            <.icon name="hero-arrow-path" class={["hl-icon size-4", @loading && "animate-spin"]} />
            Rescan
          </button>
        </:actions>
      </.page_header>

      <div class="self-start">
        <.segmented id="containers-tabs" label="Show" hang>
          <:option
            :for={tab <- tabs()}
            id={"containers-tab-#{tab}"}
            selected={@active_tab == tab}
            phx-click="switch_tab"
            phx-value-tab={tab}
          >
            {tab_label(tab)}
            <span :if={loaded?(@loading, @error)} class="opacity-60">
              {count(@containers, tab)}
            </span>
          </:option>
        </.segmented>
      </div>

      <.notice :if={@error} id="containers-error" tone="error" title="Could not read the daemon">
        {@error}
      </.notice>

      <div :if={@loading} id="containers-loading" class="hl-empty" role="status">
        <div class="hl-empty-mark">
          <.icon name="hero-arrow-path" class="hl-icon size-6 animate-spin" />
        </div>
        <strong>Inspecting every container on the daemon…</strong>
      </div>

      <div
        :if={not @loading and @active_tab == "unmanaged" and importable(@containers) != []}
        id="containers-import"
        class="hl-notice hl-info"
        role="status"
      >
        <.icon name="hero-arrow-down-tray" class="hl-icon size-5" />
        <div class="hl-row flex-1 flex-nowrap justify-between gap-4">
          <div class="min-w-0">
            <strong>{length(importable(@containers))} of these can be imported now</strong>
            <p>
              They have a folder mount under {AdoptionPolicy.adoption_root()}, so adoption
              knows where their data lives.
            </p>
          </div>
          <.link
            id="containers-review-import"
            navigate={~p"/settings?section=import"}
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            Review import
          </.link>
        </div>
      </div>

      <.empty_state
        :if={loaded?(@loading, @error) and visible(@containers, @active_tab) == []}
        id="containers-empty"
        icon="hero-cube"
        title={empty_title(@active_tab)}
      >
        {empty_message(@active_tab)}
      </.empty_state>

      <.item_list
        :if={not @loading and visible(@containers, @active_tab) != []}
        id="containers-list"
      >
        <%= for container <- visible(@containers, @active_tab) do %>
          <.container_row container={container} expanded={@expanded == container.id} />
          <.container_details :if={@expanded == container.id} container={container} />
        <% end %>
      </.item_list>
    </Layouts.app>
    """
  end

  defp loaded?(loading, error), do: not loading and is_nil(error)

  attr :container, :map, required: true
  attr :expanded, :boolean, required: true

  # One container as a list row. Built from the `hl-item` classes rather than `list_item`
  # because a created container is drawn as an info-tinted ring, which `list_item` only
  # draws in the faint tone.
  defp container_row(assigns) do
    {tone, word} = status(assigns.container.state)

    assigns =
      assign(assigns,
        tone: tone,
        word: word,
        glyph: status_glyph(tone),
        reason: skip_reason(assigns.container)
      )

    ~H"""
    <div id={"container-#{@container.id}"} class="hl-item">
      <span
        class={["hl-item-status", "hl-ink-#{@tone}"]}
        role="img"
        aria-label={@word}
        title={@word}
      >
        <span :if={@glyph == :ring} class="size-[10px] rounded-full border-2 border-current"></span>
        <.icon :if={@glyph != :ring} name={@glyph} class="hl-icon size-5" />
      </span>
      <div class="hl-item-text">
        <div class="hl-item-title">
          {@container.name}
          <span :if={@container.managed} class="hl-tag hl-primary">managed</span>
          <span :if={@container.system} class="hl-tag" data-system-role={system_role(@container)}>
            <.logo_mark size={12} />{system_role(@container)}
          </span>
          <span
            :if={not @container.managed and not @container.system and @container.in_scope}
            class="hl-tag hl-info"
          >
            importable
          </span>
          <span :if={@container.compose_project} class="hl-tag">
            {@container.compose_project}
          </span>
        </div>
        <div :if={@reason} class="hl-item-sub">{@reason}</div>
      </div>
      <span class="hl-mono w-[300px] flex-none truncate text-ink-subtle">{@container.image}</span>
      <div class="hl-item-meta w-[220px]">{plural(length(@container.mounts), "mount")}</div>
      <button
        id={"container-#{@container.id}-toggle"}
        type="button"
        class="hl-btn hl-btn-icon"
        phx-click="toggle"
        phx-value-id={@container.id}
        aria-expanded={to_string(@expanded)}
        aria-controls={"container-#{@container.id}-details"}
        aria-label={"Details of #{@container.name}"}
      >
        <.icon
          name={if @expanded, do: "hero-chevron-up", else: "hero-chevron-down"}
          class="hl-icon size-4"
        />
      </button>
    </div>
    """
  end

  attr :container, :map, required: true

  defp container_details(assigns) do
    ~H"""
    <div
      id={"container-#{@container.id}-details"}
      class="hl-stack border-t border-line bg-base-200 p-4"
    >
      <.kv_card id={"container-#{@container.id}-facts"} title="Container" icon="hero-cube">
        <.kv_row label="Container ID">
          <span class="hl-mono">{short_id(@container.id)}</span>
        </.kv_row>
        <.kv_row label="Restart policy">{@container.restart_policy || "no"}</.kv_row>
        <.kv_row :if={@container.compose_service} label="Compose service">
          {@container.compose_service}
        </.kv_row>
        <.kv_row :if={@container.user} label="Runs as">
          <span class="hl-mono">{@container.user}</span>
        </.kv_row>
        <.kv_row :if={@container.host_network} label="Network">
          host — shares the host's ports directly
        </.kv_row>
        <.kv_row :if={@container.netns_parent_container_id} label="Network namespace">
          <span class="hl-mono">inside {short_id(@container.netns_parent_container_id)}</span>
        </.kv_row>
        <.kv_row :if={@container.capabilities_add != []} label="Added capabilities">
          <span class="hl-mono">{Enum.join(@container.capabilities_add, ", ")}</span>
        </.kv_row>
        <.kv_row :if={@container.devices != []} label="Devices">
          <span class="hl-mono">{Enum.map_join(@container.devices, ", ", &device_label/1)}</span>
        </.kv_row>
      </.kv_card>

      <section class="hl-stack">
        <.section_heading id={"container-#{@container.id}-mounts-heading"} title="Mounts" />
        <p
          :if={@container.mounts == []}
          id={"container-#{@container.id}-no-mounts"}
          class="hl-subtle"
        >
          No mounts — this container keeps nothing across a recreate.
        </p>
        <.table_well
          :if={@container.mounts != []}
          id={"container-#{@container.id}-mounts"}
          rows={@container.mounts}
        >
          <:col :let={mount} label="Type">{mount.type}</:col>
          <:col :let={mount} label="Source" mono>{mount.source || "—"}</:col>
          <:col :let={mount} label="Target" mono>{mount.target || "—"}</:col>
          <:col :let={mount} label="Access">
            {if mount.rw, do: "Read-write", else: "Read-only"}
          </:col>
          <:col :let={mount} label="Tier">{mount.tier}</:col>
        </.table_well>
      </section>
    </div>
    """
  end

  defp importable(containers),
    do: Enum.filter(containers, &(not &1.managed and &1.in_scope))

  defp device_label(%{"host_path" => host, "container_path" => cont}), do: "#{host}:#{cont}"
  defp device_label(%{host_path: host, container_path: cont}), do: "#{host}:#{cont}"
  defp device_label(other), do: inspect(other)

  defp tab_label("unmanaged"), do: "Unmanaged"
  defp tab_label("managed"), do: "Managed"
  defp tab_label("system"), do: "This app"
  defp tab_label("all"), do: "All"

  defp empty_title("unmanaged"), do: "Nothing unmanaged"
  defp empty_title("managed"), do: "No managed containers"
  defp empty_title("system"), do: "No system containers found"
  defp empty_title(_), do: "No containers"

  defp empty_message("unmanaged"),
    do: "Every container on this daemon is either deployed by this app or part of it."

  defp empty_message("managed"), do: "This app has not deployed any containers yet."

  defp empty_message("system"),
    do: "That is unexpected: this app runs on at least a database and a reverse proxy."

  defp empty_message(_), do: "The daemon reports no containers at all."
end
