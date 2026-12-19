defmodule HomelabWeb.StorageLive do
  @moduledoc """
  One picture of where the bytes live: physical disks, Docker's named volumes, and every
  host folder mounted into a deployment.

  The three existed separately before this — a disk gauge on the dashboard, a volume
  size list in telemetry, and folder mounts buried one deployment at a time in an edit
  form. None of them answered the question people actually have, which is *what is on
  this disk and who put it there*. Joining them is the whole point of the page; see
  `Homelab.Storage` for how the join is made.

  ## Loading

  `GET /system/df` makes the daemon walk every volume and can take tens of seconds on a
  large host, so it is deliberately NOT on the mount path. The page renders the volume
  list immediately with sizes blank and fills them in when the accounting arrives — a
  volume list without sizes is still useful, and a page that blocks on the slowest
  possible daemon call reads as broken.

  ## Deleting

  Volume deletion is guarded against our OWN records, not Docker's RefCount, and the
  reason is in `Storage.delete_volume/2`: RefCount only counts running containers, so a
  stopped app's data looks exactly like garbage. The confirm step exists to put the
  consumer list in front of the operator before they override that.
  """

  use HomelabWeb, :live_view

  alias Homelab.Storage
  alias Homelab.Tenants

  @tabs ~w(disks volumes mounts)

  # The picker's escape hatch: a volume that does not exist on the daemon yet. Docker
  # creates a named volume on first mount, so typing a name is a legitimate way to make
  # one — the picker must not make it the only unreachable case.
  @custom_source "__custom__"

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Storage")
      |> assign(:tenants, Tenants.list_active_tenants())
      |> assign(:active_tab, "disks")
      |> assign(:custom_source, @custom_source)
      |> assign(:modal, nil)
      |> assign(:form_error, nil)
      |> assign(:confirm_delete, nil)
      |> assign(:usage, :loading)
      |> assign(:volume_form, blank_volume_form())
      |> assign(:mount_form, blank_mount_form())
      |> assign(:root_form, %{"name" => "", "path" => ""})
      |> load_inventory()

    if connected?(socket), do: send(self(), :load_usage)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @tabs, do: params["tab"], else: "disks"
    {:noreply, assign(socket, :active_tab, tab)}
  end

  @impl true
  def handle_info(:load_usage, socket) do
    usage = Storage.docker_usage()

    {:noreply,
     socket
     |> assign(:usage, usage)
     |> assign(:volumes, Storage.volumes(socket.assigns.consumers, usage))}
  end

  # --- navigation ----------------------------------------------------------

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) when tab in @tabs do
    {:noreply,
     socket
     |> assign(:active_tab, tab)
     |> push_patch(to: ~p"/storage?tab=#{tab}")}
  end

  def handle_event("refresh", _params, socket) do
    send(self(), :load_usage)
    {:noreply, socket |> assign(:usage, :loading) |> load_inventory()}
  end

  def handle_event("open_modal", %{"modal" => modal}, socket) do
    {:noreply, socket |> assign(:modal, modal) |> assign(:form_error, nil)}
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:modal, nil)
     |> assign(:form_error, nil)
     |> assign(:confirm_delete, nil)
     |> assign(:volume_form, blank_volume_form())
     |> assign(:mount_form, blank_mount_form())
     |> assign(:root_form, %{"name" => "", "path" => ""})}
  end

  # --- create a volume -----------------------------------------------------

  def handle_event("volume_form_changed", %{"volume" => params}, socket) do
    {:noreply, assign(socket, :volume_form, Map.merge(blank_volume_form(), params))}
  end

  def handle_event("create_volume", %{"volume" => params}, socket) do
    # A "docker-managed" volume must not carry a device even if the operator typed one
    # before switching the radio back — the field stays visible while they decide, and
    # sending a stale path would silently bind the volume somewhere they deselected.
    attrs = %{
      "name" => params["name"],
      "device" => if(params["backing"] == "folder", do: params["device"], else: "")
    }

    case Storage.create_volume(attrs) do
      {:ok, name} ->
        # Re-ask for sizes: the new volume is 0 bytes, but the accounting is also where
        # its RefCount comes from, and a volume missing from it renders with no size at all.
        send(self(), :load_usage)

        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:volume_form, blank_volume_form())
         |> load_inventory()
         |> put_flash(:info, "Created volume #{name}.")}

      {:error, message} ->
        {:noreply, assign(socket, :form_error, message)}
    end
  end

  def handle_event("ask_delete_volume", %{"name" => name}, socket) do
    volume = Enum.find(volume_list(socket), &(&1.name == name))
    {:noreply, assign(socket, :confirm_delete, volume)}
  end

  def handle_event("delete_volume", %{"name" => name}, socket) do
    # `force` because the confirm dialog IS the acknowledgement — it lists the consumers
    # by name before this event can fire.
    case Storage.delete_volume(name, force: true) do
      :ok ->
        send(self(), :load_usage)

        {:noreply,
         socket
         |> assign(:confirm_delete, nil)
         |> load_inventory()
         |> put_flash(:info, "Deleted volume #{name}.")}

      {:error, message} ->
        {:noreply, socket |> assign(:confirm_delete, nil) |> put_flash(:error, message)}
    end
  end

  # --- attach a mount ------------------------------------------------------

  def handle_event("mount_form_changed", %{"mount" => params}, socket) do
    {:noreply, assign(socket, :mount_form, Map.merge(blank_mount_form(), params))}
  end

  # Opens the mount modal with this volume already chosen. The volume list is where an
  # operator is actually looking when they decide to mount something, and making them
  # re-find it by name in a second control is how the picker below would go unused.
  def handle_event("mount_volume", %{"name" => name}, socket) do
    {:noreply,
     socket
     |> assign(:modal, "mount")
     |> assign(:form_error, nil)
     |> assign(
       :mount_form,
       blank_mount_form()
       |> Map.put("type", "volume")
       |> Map.put("source_choice", name)
     )}
  end

  def handle_event("attach_mount", %{"mount" => params}, socket) do
    row = %{
      "container_path" => params["container_path"],
      "source" => resolve_source(params),
      "type" => params["type"],
      "read_only" => params["read_only"]
    }

    if params["deployment_id"] in [nil, ""] do
      {:noreply, assign(socket, :form_error, "pick a deployment to mount into")}
    else
      case Storage.attach_mount(params["deployment_id"], row) do
        {:ok, deployment} ->
          {:noreply,
           socket
           |> assign(:modal, nil)
           |> assign(:mount_form, blank_mount_form())
           |> load_inventory()
           |> put_flash(
             :info,
             "Mounted into #{deployment.app_template.name} — recreating the container."
           )}

        {:error, message} ->
          {:noreply, assign(socket, :form_error, message)}
      end
    end
  end

  # --- mount roots ---------------------------------------------------------

  def handle_event("add_root", %{"root" => params}, socket) do
    case Storage.put_mount_root(params["name"], params["path"]) do
      {:ok, _roots} ->
        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:root_form, %{"name" => "", "path" => ""})
         |> load_inventory()
         |> put_flash(:info, "Registered #{params["name"]}.")}

      {:error, message} ->
        {:noreply, assign(socket, :form_error, message)}
    end
  end

  def handle_event("delete_root", %{"name" => name}, socket) do
    Storage.delete_mount_root(name)
    {:noreply, socket |> load_inventory() |> put_flash(:info, "Forgot #{name}.")}
  end

  # --- loading -------------------------------------------------------------

  # The consumer index walks every deployment, so it is built once here and handed to
  # both the volume and bind lists rather than rebuilt per section.
  defp load_inventory(socket) do
    consumers = Storage.consumer_index()
    roots = Storage.mount_roots()
    usage = Map.get(socket.assigns, :usage, :loading)

    socket
    |> assign(:consumers, consumers)
    |> assign(:roots, roots)
    |> assign(:disks, Storage.host_disks())
    |> assign(:binds, Storage.binds(consumers, roots))
    |> assign(:volumes, Storage.volumes(consumers, usage))
    |> assign(:deployments, Storage.attachable_deployments())
  end

  defp blank_volume_form,
    do: %{"name" => "", "backing" => "docker", "device" => ""}

  # `source_choice` is the picker's value; `source` is the typed name behind
  # `@custom_source`. `attach_mount` resolves the two into the single source the row
  # actually needs — see `resolve_source/1`.
  defp blank_mount_form,
    do: %{
      "deployment_id" => "",
      "type" => "bind",
      "source_choice" => "",
      "source" => "",
      "container_path" => "",
      "read_only" => "false"
    }

  defp registered_paths(roots) do
    roots |> Enum.map(& &1.path) |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
  end

  defp volume_list(socket) do
    case socket.assigns.volumes do
      {:ok, volumes} -> volumes
      _ -> []
    end
  end

  # The volumes the picker offers. An unreadable daemon offers none rather than failing
  # the render — the "type a name" path still works, so the form stays usable.
  defp volume_options(%{volumes: {:ok, volumes}}), do: volumes
  defp volume_options(_assigns), do: []

  defp volume_option_label(%{name: name, size: size}) when is_number(size),
    do: "#{name} · #{format_bytes(size)}"

  defp volume_option_label(%{name: name}), do: name

  # The picker's options in order: a new volume derived from the deployment, every volume
  # on the daemon as one group, then the typed-name mode.
  defp volume_picker_options(assigns) do
    on_host = Enum.map(volume_options(assigns), &{volume_option_label(&1), &1.name})

    [{"New volume named after this deployment", ""}] ++
      if(on_host == [], do: [], else: [{"On this host", on_host}]) ++
      [{"Type a name…", @custom_source}]
  end

  defp deployment_options(deployments) do
    Enum.map(deployments, fn deployment ->
      {"#{deployment.app_template.name} (#{deployment.tenant && deployment.tenant.slug})",
       deployment.id}
    end)
  end

  # What the picker and the text field mean together.
  #
  # A bind has no picker: its source is the host path, typed. For a named volume the
  # choice wins, except on `@custom_source`, where the choice is only a mode and the
  # typed name is the answer. Blank stays blank, which is what tells `SpecBuilder` to
  # derive a tenant-scoped managed name — the behaviour this page had before, and the
  # one an operator gets by not touching the control.
  defp resolve_source(%{"type" => "bind"} = params), do: params["source"]

  defp resolve_source(%{"source_choice" => @custom_source} = params), do: params["source"]
  defp resolve_source(%{"source_choice" => choice}) when is_binary(choice), do: choice
  defp resolve_source(params), do: params["source"]

  # --- formatting ----------------------------------------------------------

  defp format_bytes(bytes) when is_number(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 1)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 1)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 1)} KB"
      true -> "#{bytes} B"
    end
  end

  defp format_bytes(_), do: "—"

  defp bar_tone(percent) when is_number(percent) do
    cond do
      percent >= 90 -> "bg-error"
      percent >= 75 -> "bg-warning"
      true -> "bg-primary"
    end
  end

  defp bar_tone(_), do: "bg-primary"

  defp tabs, do: @tabs

  defp tab_label("disks"), do: "Disks"
  defp tab_label("volumes"), do: "Volumes"
  defp tab_label("mounts"), do: "Folder mounts"

  defp tab_count("disks", assigns), do: length(assigns.disks)
  defp tab_count("volumes", %{volumes: {:ok, volumes}}), do: length(volumes)
  defp tab_count("volumes", _assigns), do: nil
  defp tab_count("mounts", assigns), do: length(assigns.binds)

  # Rows of a table whose records have no id of their own (disks, roots and folders are
  # keyed by a path or a free-text name), paired with their position for the row's DOM id.
  defp indexed(rows), do: Enum.with_index(rows)
  defp unindex({row, _index}), do: row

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
      <.page_header id="storage-header" title="Storage">
        <:actions>
          <button
            id="storage-refresh"
            type="button"
            phx-click="refresh"
            class="hl-btn hl-btn-secondary"
          >
            <span :if={@usage == :loading} id="storage-refresh-spinner" class="hl-spin">
              <.icon name="hero-arrow-path" class="hl-icon size-4" />
            </span>
            <.icon :if={@usage != :loading} name="hero-arrow-path" class="hl-icon size-4" /> Refresh
          </button>
        </:actions>
      </.page_header>

      <div id="storage-stats" class="hl-grid">
        <.stat_tile
          id="stat-disks"
          label="Disks"
          value={to_string(length(@disks))}
          hint={"#{format_bytes(Enum.sum_by(@disks, & &1.used))} used"}
        />
        <.stat_tile
          id="stat-volumes"
          label="Volumes"
          value={volume_count(@volumes)}
          hint={usage_hint(@usage)}
        />
        <.stat_tile
          id="stat-mounts"
          label="Folder mounts"
          value={to_string(length(@binds))}
          hint={"across #{bind_consumer_count(@binds)} mounts"}
        />
        <.stat_tile
          id="stat-reclaimable"
          label="Reclaimable"
          value={reclaimable(@usage)}
          hint="volumes nothing references"
        />
      </div>

      <div class="hl-row justify-between">
        <.segmented id="storage-tabs" label="Show" hang>
          <:option
            :for={tab <- tabs()}
            id={"storage-tab-#{tab}"}
            selected={@active_tab == tab}
            phx-click="switch_tab"
            phx-value-tab={tab}
          >
            {tab_label(tab)}
            <span :if={tab_count(tab, assigns)} class="tabular-nums">{tab_count(tab, assigns)}</span>
          </:option>
        </.segmented>

        <button
          :if={@active_tab == "volumes"}
          id="new-volume"
          type="button"
          phx-click="open_modal"
          phx-value-modal="volume"
          class="hl-btn hl-btn-secondary"
        >
          <.icon name="hero-plus" class="hl-icon size-4" />New volume
        </button>
        <button
          :if={@active_tab == "mounts"}
          id="add-mount"
          type="button"
          phx-click="open_modal"
          phx-value-modal="mount"
          class="hl-btn hl-btn-secondary"
        >
          <.icon name="hero-plus" class="hl-icon size-4" />Add mount
        </button>
      </div>

      <%= case @active_tab do %>
        <% "disks" -> %>
          {render_disks(assigns)}
        <% "volumes" -> %>
          {render_volumes(assigns)}
        <% _ -> %>
          {render_mounts(assigns)}
      <% end %>

      {render_modals(assigns)}
    </Layouts.app>
    """
  end

  # --- Disks ---------------------------------------------------------------

  defp render_disks(assigns) do
    ~H"""
    <section id="storage-disks">
      <.empty_state
        :if={@disks == []}
        id="disks-empty"
        icon="hero-server-stack"
        title="No filesystems reported"
      >
        <code class="hl-mono">df</code>
        reported no real filesystems. In a stripped container it may not be on PATH.
      </.empty_state>

      <.table_well
        :if={@disks != []}
        id="disks-table"
        rows={indexed(@disks)}
        row_id={fn {_disk, index} -> "disk-#{index}" end}
        row_item={&unindex/1}
      >
        <:col :let={disk} label="Disk" mono>{disk.mount}</:col>
        <:col :let={disk} label="Use">
          <div class="flex items-center gap-3">
            <div
              class="h-2 w-32 flex-none overflow-hidden rounded-full bg-base-100"
              role="meter"
              aria-label={"#{disk.mount} use"}
              aria-valuemin="0"
              aria-valuemax="100"
              aria-valuenow={Float.round(disk.percent, 1)}
            >
              <div
                class={["h-full rounded-full", bar_tone(disk.percent)]}
                style={"width: #{min(disk.percent, 100)}%"}
              >
              </div>
            </div>
            <span class="tabular-nums">{Float.round(disk.percent, 1)}%</span>
          </div>
        </:col>
        <:col :let={disk} label="Used" num>{format_bytes(disk.used)}</:col>
        <:col :let={disk} label="Size" num>{format_bytes(disk.total)}</:col>
        <:col :let={disk} label="Mounted from here">
          <span :if={binds_on(@binds, disk) == []} class="text-ink-faint">—</span>
          <div
            :for={bind <- binds_on(@binds, disk)}
            class="flex flex-wrap items-baseline gap-x-1.5"
          >
            <span class="hl-mono text-ink">{bind.source}</span>
            <span class="hl-subtle">{Enum.map_join(bind.consumers, ", ", & &1.name)}</span>
          </div>
        </:col>
      </.table_well>
    </section>
    """
  end

  # --- Volumes -------------------------------------------------------------

  defp render_volumes(assigns) do
    ~H"""
    <section id="storage-volumes" class="flex flex-col gap-4">
      <p :if={@usage == :loading} id="volumes-sizing" class="hl-subtle">
        Asking the daemon for volume sizes — this can take a while on a big host.
      </p>

      <.notice
        :if={match?({:error, _}, @volumes)}
        id="volumes-error"
        tone="error"
        title="Could not list volumes"
      >
        Refresh to ask the daemon again.
        <:details>{inspect(elem(@volumes, 1))}</:details>
      </.notice>

      <.empty_state
        :if={@volumes == {:ok, []}}
        id="volumes-empty"
        icon="hero-circle-stack"
        title="No named volumes on this daemon yet"
      >
        New volume creates one.
      </.empty_state>

      <.table_well
        :if={match?({:ok, [_ | _]}, @volumes)}
        id="volumes-table"
        rows={elem(@volumes, 1)}
        row_id={&"volume-#{&1.name}"}
      >
        <:col :let={volume} label="Volume">
          <div class="hl-mono break-all">{volume.name}</div>
          <div class="hl-row mt-1 gap-1">
            <span :if={volume.managed} class="hl-tag">Managed</span>
            <span :if={volume.adopted} class="hl-tag">Adopted</span>
            <span :if={app_count(volume.consumers) > 1} class="hl-tag">
              Shared by {app_count(volume.consumers)} apps
            </span>
            <span :if={volume.consumers == [] and volume.in_use == false} class="text-xs">
              <.state tone="warning">Unreferenced</.state>
            </span>
          </div>
        </:col>
        <:col :let={volume} label="Used by">
          <p :if={volume.consumers == []} class="hl-subtle">No deployment mounts this.</p>
          <.consumers consumers={volume.consumers} />
          <p
            :if={volume.consumers != [] and Enum.all?(volume.consumers, & &1.borrowed)}
            class="hl-subtle mt-1"
          >
            Every deployment here borrows this volume; none of them owns it.
          </p>
        </:col>
        <:col :let={volume} label="Size" num>
          <span class={is_nil(volume.size) && "text-ink-faint"}>{format_bytes(volume.size)}</span>
        </:col>
        <:col :let={volume} label="Driver" mono>{volume.driver || "—"}</:col>
        <:action :let={volume}>
          <button
            id={"volume-#{volume.name}-mount"}
            type="button"
            phx-click="mount_volume"
            phx-value-name={volume.name}
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            Mount…
          </button>
          <button
            id={"volume-#{volume.name}-delete"}
            type="button"
            phx-click="ask_delete_volume"
            phx-value-name={volume.name}
            class="hl-btn hl-btn-sm hl-btn-danger"
          >
            Delete…
          </button>
        </:action>
      </.table_well>
    </section>
    """
  end

  # --- Folder mounts -------------------------------------------------------

  defp render_mounts(assigns) do
    ~H"""
    <section id="storage-mounts" class="flex flex-col gap-6">
      <section id="mount-roots">
        <.section_heading id="mount-roots-heading" title="Mount roots">
          <:actions>
            <button
              id="register-root"
              type="button"
              phx-click="open_modal"
              phx-value-modal="root"
              class="hl-btn hl-btn-sm hl-btn-secondary"
            >
              <.icon name="hero-plus" class="hl-icon size-4" />Register…
            </button>
          </:actions>
        </.section_heading>
        <p class="hl-subtle mb-3">
          Names for host paths you mount from often. The built-in roots are set in
          Settings → Infrastructure.
        </p>
        <.table_well
          id="mount-roots-table"
          rows={indexed(@roots)}
          row_id={fn {_root, index} -> "mount-root-#{index}" end}
          row_item={&unindex/1}
        >
          <:col :let={root} label="Name">
            {root.name}
            <span :if={root.builtin} class="hl-tag ml-2">Built-in</span>
          </:col>
          <:col :let={root} label="Host path" mono>{root.path || "Not set"}</:col>
          <:action :let={root}>
            <button
              :if={not root.builtin}
              type="button"
              phx-click="delete_root"
              phx-value-name={root.name}
              class="hl-btn hl-btn-sm hl-btn-danger"
            >
              Forget
            </button>
          </:action>
        </.table_well>
      </section>

      <section id="folder-mounts">
        <.section_heading id="folder-mounts-heading" title="Host folders" />

        <.empty_state
          :if={@binds == []}
          id="binds-empty"
          icon="hero-folder"
          title="No deployment mounts a host folder"
        >
          Everything lives in named volumes.
        </.empty_state>

        <.table_well
          :if={@binds != []}
          id="binds-table"
          rows={indexed(@binds)}
          row_id={fn {_bind, index} -> "bind-#{index}" end}
          row_item={&unindex/1}
        >
          <:col :let={bind} label="Folder">
            <div class="hl-mono break-all">{bind.source}</div>
            <div
              :if={bind.root || app_count(bind.consumers) > 1}
              class="hl-row mt-1 gap-1"
            >
              <span :if={bind.root} class="hl-tag">Under {bind.root.name}</span>
              <span :if={app_count(bind.consumers) > 1} class="hl-tag">
                Shared by {app_count(bind.consumers)} apps
              </span>
            </div>
          </:col>
          <:col :let={bind} label="Used by">
            <.consumers consumers={bind.consumers} />
          </:col>
          <:col :let={bind} label="Disk">
            <%= if bind.disk do %>
              <span class="hl-mono text-ink">{bind.disk.mount}</span>
              <div class="hl-subtle">{Float.round(bind.disk.percent, 0)}% full</div>
            <% else %>
              <.state tone="warning">Not on any filesystem this process can see</.state>
            <% end %>
          </:col>
        </.table_well>
      </section>
    </section>
    """
  end

  # The deployments that mount one volume or folder, each linking to its page, with where
  # it mounts it and how.
  attr :consumers, :list, required: true

  defp consumers(assigns) do
    ~H"""
    <div :for={consumer <- @consumers} class="flex flex-wrap items-baseline gap-x-1.5">
      <.link
        navigate={~p"/deployments/#{consumer.deployment_id}"}
        class="text-ink hover:underline"
      >
        {consumer.name}
      </.link>
      <span class="hl-mono hl-subtle">{consumer.container_path}</span>
      <span :if={consumer.read_only} class="hl-subtle">· read-only</span>
      <span :if={consumer.borrowed} class="hl-subtle">· borrowed</span>
    </div>
    """
  end

  # --- Modals --------------------------------------------------------------

  defp render_modals(assigns) do
    ~H"""
    <%= cond do %>
      <% @confirm_delete -> %>
        {render_confirm_delete(assigns)}
      <% @modal == "volume" -> %>
        {render_volume_modal(assigns)}
      <% @modal == "mount" -> %>
        {render_mount_modal(assigns)}
      <% @modal == "root" -> %>
        {render_root_modal(assigns)}
      <% true -> %>
    <% end %>
    """
  end

  defp render_volume_modal(assigns) do
    ~H"""
    <.dialog
      id="volume-dialog"
      icon="hero-circle-stack"
      title="New volume"
      sub="Labelled homelab.managed=true, so the orphan sweep and the adoption scan both recognise it as ours."
      on_cancel="close_modal"
    >
      <form
        id="volume-form"
        phx-submit="create_volume"
        phx-change="volume_form_changed"
        class="flex flex-col gap-3"
      >
        <.input
          id="volume-name"
          name="volume[name]"
          value={@volume_form["name"]}
          label="Name"
          placeholder="media-cache"
          autocomplete="off"
          class="hl-input hl-mono"
        />

        <fieldset id="volume-backing" class="hl-field">
          <legend class="mb-1.5">Where the bytes go</legend>
          <div class="flex flex-col gap-2">
            <.backing_option
              id="volume-backing-docker"
              value="docker"
              checked={@volume_form["backing"] != "folder"}
              title="Docker-managed"
            >
              Docker picks the location under its data root. Only Docker can find it again.
            </.backing_option>
            <.backing_option
              id="volume-backing-folder"
              value="folder"
              checked={@volume_form["backing"] == "folder"}
              title="Backed by a host folder"
            >
              A named volume whose bytes live in a folder you chose, so they can be backed up,
              moved, or read with <code class="hl-mono">ls</code>. The folder must already exist.
            </.backing_option>
          </div>
        </fieldset>

        <div :if={@volume_form["backing"] == "folder"}>
          <.input
            id="volume-device"
            name="volume[device]"
            value={@volume_form["device"]}
            label="Host folder"
            placeholder="/mnt/tank/media-cache"
            autocomplete="off"
            class="hl-input hl-mono"
          />
          <p :if={registered_paths(@roots) != ""} class="hl-subtle">
            Registered roots:
            <span id="registered-roots" class="hl-mono">{registered_paths(@roots)}</span>
          </p>
        </div>

        <p :if={@form_error} id="volume-form-error" class="hl-err text-sm">{@form_error}</p>
      </form>
      <:actions>
        <button id="volume-cancel" type="button" class="hl-btn" phx-click="close_modal">
          Cancel
        </button>
        <button id="volume-submit" type="submit" form="volume-form" class="hl-btn hl-btn-primary">
          Create volume
        </button>
      </:actions>
    </.dialog>
    """
  end

  attr :id, :string, required: true
  attr :value, :string, required: true
  attr :checked, :boolean, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true

  defp backing_option(assigns) do
    ~H"""
    <label
      id={@id}
      class={[
        "flex cursor-pointer items-start gap-3 rounded-md border p-3 transition-colors",
        "hover:bg-wash",
        if(@checked, do: "border-primary bg-primary-wash", else: "border-line-strong")
      ]}
    >
      <input
        type="radio"
        name="volume[backing]"
        value={@value}
        checked={@checked}
        class="mt-0.5 accent-primary"
      />
      <span>
        <span class="block text-sm font-medium text-ink">{@title}</span>
        <span class="mt-0.5 block text-xs font-normal text-ink-subtle">
          {render_slot(@inner_block)}
        </span>
      </span>
    </label>
    """
  end

  defp render_mount_modal(assigns) do
    ~H"""
    <.dialog
      id="mount-dialog"
      icon="hero-squares-plus"
      title="Add a mount"
      sub="The deployment is recreated so the container picks it up. Its existing volumes are kept."
      on_cancel="close_modal"
    >
      <form
        id="mount-form"
        phx-submit="attach_mount"
        phx-change="mount_form_changed"
        class="flex flex-col gap-3"
      >
        <.input
          id="mount-deployment"
          type="select"
          name="mount[deployment_id]"
          label="Deployment"
          prompt="Choose a deployment…"
          options={deployment_options(@deployments)}
          value={@mount_form["deployment_id"]}
        />

        <.input
          id="mount-type"
          type="select"
          name="mount[type]"
          label="Kind"
          options={[{"Host folder (bind)", "bind"}, {"Named volume", "volume"}]}
          value={@mount_form["type"]}
        />

        <%!-- A named volume is CHOSEN from what the daemon actually has; a bind is typed,
              because a host path has no list to pick from. --%>
        <div :if={@mount_form["type"] == "volume"}>
          <.input
            id="mount-source-choice"
            type="select"
            name="mount[source_choice]"
            label="Volume"
            options={volume_picker_options(assigns)}
            value={@mount_form["source_choice"]}
          />

          <.input
            :if={@mount_form["source_choice"] == @custom_source}
            id="mount-source-name"
            name="mount[source]"
            value={@mount_form["source"]}
            placeholder="media-cache"
            autocomplete="off"
            aria-label="Volume name"
            class="hl-input hl-mono"
          />

          <p class="hl-subtle">
            Any volume on this host can go into any deployment — that is how one library
            serves several apps. Mark it read-only below unless this app should write to it.
          </p>
        </div>

        <.input
          :if={@mount_form["type"] != "volume"}
          id="mount-source-path"
          name="mount[source]"
          value={@mount_form["source"]}
          label="Host path"
          placeholder="/mnt/tank/media"
          autocomplete="off"
          class="hl-input hl-mono"
        />

        <.input
          id="mount-container-path"
          name="mount[container_path]"
          value={@mount_form["container_path"]}
          label="Path inside the container"
          placeholder="/media"
          autocomplete="off"
          class="hl-input hl-mono"
        />

        <.input
          id="mount-read-only"
          type="checkbox"
          name="mount[read_only]"
          label="Read-only"
          checked={@mount_form["read_only"] == "true"}
        />

        <p :if={@form_error} id="mount-form-error" class="hl-err text-sm">{@form_error}</p>
      </form>
      <:actions>
        <button id="mount-cancel" type="button" class="hl-btn" phx-click="close_modal">
          Cancel
        </button>
        <button id="mount-submit" type="submit" form="mount-form" class="hl-btn hl-btn-primary">
          Add mount and recreate
        </button>
      </:actions>
    </.dialog>
    """
  end

  defp render_root_modal(assigns) do
    ~H"""
    <.dialog
      id="root-dialog"
      icon="hero-folder"
      title="Register a mount root"
      sub="A name for a host path you mount from often. Nothing on disk is created or moved."
      on_cancel="close_modal"
    >
      <form id="root-form" phx-submit="add_root" class="flex flex-col gap-3">
        <.input
          id="root-name"
          name="root[name]"
          value={@root_form["name"]}
          label="Name"
          placeholder="tank"
          autocomplete="off"
        />
        <.input
          id="root-path"
          name="root[path]"
          value={@root_form["path"]}
          label="Host path"
          placeholder="/mnt/tank"
          autocomplete="off"
          class="hl-input hl-mono"
        />
        <p :if={@form_error} id="root-form-error" class="hl-err text-sm">{@form_error}</p>
      </form>
      <:actions>
        <button id="root-cancel" type="button" class="hl-btn" phx-click="close_modal">
          Cancel
        </button>
        <button id="root-submit" type="submit" form="root-form" class="hl-btn hl-btn-primary">
          Register
        </button>
      </:actions>
    </.dialog>
    """
  end

  defp render_confirm_delete(assigns) do
    ~H"""
    <.dialog
      id="delete-volume-dialog"
      icon="hero-trash"
      title={"Delete #{@confirm_delete.name}?"}
      sub="Docker refuses to delete a volume a running container holds. Nothing else stands between this and the data."
      on_cancel="close_modal"
    >
      <%= if @confirm_delete.consumers != [] do %>
        <.notice
          id="delete-volume-consumers"
          tone="error"
          title={
            "#{length(@confirm_delete.consumers)} " <>
              if(length(@confirm_delete.consumers) == 1,
                do: "deployment still mounts it",
                else: "deployments still mount it"
              )
          }
        >
          A stopped deployment still owns its data. Deleting this destroys it.
        </.notice>
        <ul id="delete-volume-consumer-list" class="mt-3 flex flex-col gap-1">
          <li
            :for={consumer <- @confirm_delete.consumers}
            class="flex flex-wrap items-baseline gap-x-1.5 text-ink"
          >
            {consumer.name}
            <span class="hl-mono hl-subtle">{consumer.container_path}</span>
            <span class="hl-subtle">· {consumer.status}</span>
          </li>
        </ul>
      <% else %>
        <p id="delete-volume-unclaimed" class="hl-muted">
          No deployment in this app's records mounts it. It may still belong to a container
          this app does not manage — check
          <.link navigate={~p"/containers"} class="text-primary-text hover:underline">
            Containers
          </.link>
          first.
        </p>
      <% end %>
      <:actions>
        <button id="delete-volume-cancel" type="button" class="hl-btn" phx-click="close_modal">
          Keep it
        </button>
        <button
          id="delete-volume-confirm"
          type="button"
          phx-click="delete_volume"
          phx-value-name={@confirm_delete.name}
          class="hl-btn hl-btn-confirm"
        >
          Delete volume
        </button>
      </:actions>
    </.dialog>
    """
  end

  # --- summary helpers -----------------------------------------------------

  defp volume_count({:ok, volumes}), do: to_string(length(volumes))
  defp volume_count(_), do: "—"

  defp usage_hint(:loading), do: "sizing…"
  defp usage_hint({:ok, %{volumes: %{size: size}}}), do: "#{format_bytes(size)} total"
  defp usage_hint(_), do: "sizes unavailable"

  defp reclaimable({:ok, %{volumes: %{reclaimable: bytes}}}), do: format_bytes(bytes)
  defp reclaimable(_), do: "—"

  defp bind_consumer_count(binds),
    do: binds |> Enum.sum_by(&length(&1.consumers)) |> to_string()

  defp binds_on(binds, disk),
    do: Enum.filter(binds, &(&1.disk && &1.disk.mount == disk.mount))

  # How many deployments mount one volume or folder; one deployment mounting it at two
  # paths is still one app.
  defp app_count(consumers),
    do: consumers |> Enum.uniq_by(& &1.deployment_id) |> length()

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :hint, :string, default: nil

  defp stat_tile(assigns) do
    ~H"""
    <div id={@id} class="hl-card hl-stat">
      <span class="hl-caps">{@label}</span>
      <strong>{@value}</strong>
      <span :if={@hint} class="hl-subtle">{@hint}</span>
    </div>
    """
  end
end
