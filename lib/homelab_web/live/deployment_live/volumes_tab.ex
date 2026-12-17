defmodule HomelabWeb.DeploymentLive.VolumesTab do
  @moduledoc """
  The Volumes tab of a deployment: what is mounted where, and the editor that picks
  each mount's kind — a managed volume, a shared one, or a host folder.
  """
  use HomelabWeb, :html

  alias Homelab.Deployments.Access
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Deployments.VolumeSpec
  alias Phoenix.LiveView.JS

  @kinds [{"managed", "Managed"}, {"shared", "Shared volume"}, {"bind", "Folder"}]

  attr :admin?, :boolean, required: true, doc: "whether the viewer may edit the mounts"
  attr :deployment, :map, required: true
  attr :volumes_edit_mode, :boolean, required: true
  attr :volumes_rows, :list, required: true
  attr :known_volumes, :list, required: true

  attr :known_volumes_error, :any,
    default: nil,
    doc: "why the daemon's volume list could not be read, when it could not"

  def tab(assigns) do
    mounts = Access.effective_volumes(assigns.deployment)

    # Each mount keeps its position in the effective list, because that is the index
    # `start_volumes_edit` gives its editor row and `remove_volume` deletes by.
    indexed = Enum.with_index(mounts)
    {folders, named} = Enum.split_with(indexed, fn {vol, _idx} -> VolumeSpec.bind?(vol) end)

    assigns =
      assign(assigns,
        app: assigns.deployment.app_template.name,
        mount_count: length(mounts),
        named: named,
        folders: folders,
        changes: unsaved_changes(assigns.volumes_rows, mounts),
        kinds: @kinds
      )

    ~H"""
    <div id="volumes-tab" class="flex flex-col gap-6">
      <.page_header id="volumes-header" title="Volumes">
        <:fact>{@mount_count} {if @mount_count == 1, do: "mount", else: "mounts"}</:fact>
        <:actions :if={@admin?}>
          <%= if @volumes_edit_mode do %>
            <button
              id="volumes-cancel"
              type="button"
              class="hl-btn hl-btn-secondary"
              phx-click="cancel_volumes_edit"
            >
              Cancel
            </button>
            <button
              id="volumes-add"
              type="button"
              class="hl-btn hl-btn-secondary"
              phx-click="add_volume"
            >
              <.icon name="hero-plus" class="hl-icon size-4" />Add mount
            </button>
          <% else %>
            <button
              id="volumes-edit"
              type="button"
              class="hl-btn hl-btn-secondary"
              phx-click="start_volumes_edit"
            >
              <.icon name="hero-pencil-square" class="hl-icon size-4" />Edit
            </button>
            <%!-- Adding happens in the editor, so this opens it with one new row. --%>
            <button
              id="volumes-add"
              type="button"
              class="hl-btn hl-btn-secondary"
              phx-click={JS.push("start_volumes_edit") |> JS.push("add_volume")}
            >
              <.icon name="hero-plus" class="hl-icon size-4" />Add mount
            </button>
          <% end %>
        </:actions>
      </.page_header>

      <div
        :if={!@volumes_edit_mode and @mount_count > 0}
        id="volumes-table"
        class="flex flex-col gap-6"
      >
        <section :if={@named != []} id="volumes-named">
          <.section_heading title="Volumes" />
          <.item_list id="volumes-named-list">
            <.mount_row
              :for={{vol, idx} <- @named}
              admin?={@admin?}
              vol={vol}
              idx={idx}
              deployment={@deployment}
              app={@app}
            />
          </.item_list>
        </section>

        <section :if={@folders != []} id="volumes-folders">
          <.section_heading title="Host folders" />
          <.item_list id="volumes-folders-list">
            <.mount_row
              :for={{vol, idx} <- @folders}
              admin?={@admin?}
              vol={vol}
              idx={idx}
              deployment={@deployment}
              app={@app}
            />
          </.item_list>
        </section>
      </div>

      <.empty_state
        :if={!@volumes_edit_mode and @mount_count == 0}
        id="volumes-empty"
        icon="hero-circle-stack"
        title="No volumes configured"
      >
        Files {@app} writes are lost each time its container is recreated.
      </.empty_state>

      <.form
        :if={@volumes_edit_mode}
        for={%{}}
        as={:volumes}
        id="volumes-form"
        phx-change="volumes_changed"
        phx-submit="save_volumes"
        class="flex flex-col gap-4"
      >
        <.notice
          :if={@known_volumes_error}
          id="volumes-list-error"
          tone="error"
          title="Could not read this host's volumes from Docker"
        >
          Saving is refused until it answers: that list decides whether a shared volume
          belongs to another app.
          <:details>{inspect(@known_volumes_error)}</:details>
        </.notice>

        <.notice
          :if={
            !@known_volumes_error and @known_volumes == [] and
              Enum.any?(@volumes_rows, &(VolumeSpec.kind(&1) == "shared"))
          }
          id="volumes-none-reported"
          tone="warning"
          title="This host reported no volumes"
        >
          A shared volume can only keep the volume it already names.
        </.notice>

        <.item_list :if={@volumes_rows != []} id="volumes-edit-list">
          <.editor_row
            :for={{vol, idx} <- Enum.with_index(@volumes_rows)}
            vol={vol}
            idx={idx}
            deployment={@deployment}
            app={@app}
            rows={@volumes_rows}
            known_volumes={@known_volumes}
            kinds={@kinds}
          />
        </.item_list>

        <.empty_state
          :if={@volumes_rows == []}
          id="volumes-edit-empty"
          icon="hero-circle-stack"
          title="No mounts"
        >
          Saving detaches every mount from {@app}. The data stays on this host.
        </.empty_state>

        <%!-- Rendered here rather than in `Layouts.app`'s footer slot: this component is
              called inside the page's inner block, which cannot fill the layout's slots.
              The Save button sits inside the form, so it submits every row. --%>
        <.savebar id="volumes-savebar" changes={@changes}>
          <:consequence>
            <.pill tone="warning">Recreates the container</.pill>
          </:consequence>
          <:actions>
            <button
              id="volumes-discard"
              type="button"
              class="hl-btn"
              phx-click="cancel_volumes_edit"
            >
              Discard
            </button>
            <.button
              id="volumes-save"
              type="submit"
              label="Save"
              class="hl-btn hl-btn-primary"
            />
          </:actions>
        </.savebar>
      </.form>
    </div>
    """
  end

  attr :admin?, :boolean, required: true
  attr :vol, :map, required: true
  attr :idx, :integer, required: true
  attr :deployment, :map, required: true
  attr :app, :string, required: true

  defp mount_row(assigns) do
    bind? = VolumeSpec.bind?(assigns.vol)
    path = VolumeSpec.normalize(assigns.vol)["container_path"]

    assigns =
      assign(assigns,
        bind?: bind?,
        path: path,
        sub: mount_sub(assigns.vol, assigns.deployment)
      )

    ~H"""
    <.list_item
      id={"volume-mount-#{@idx}"}
      tone="subtle"
      status={if(@bind?, do: "Folder", else: "Volume")}
      status_icon={if(@bind?, do: "hero-folder-mini", else: "hero-circle-stack-mini")}
    >
      <:title><span class="hl-mono">{@path || "—"}</span></:title>
      <:sub>{@sub}</:sub>
      <:actions :if={@admin?}>
        <.overflow_menu
          id={"volume-mount-#{@idx}-menu"}
          label={"Actions for #{@path}"}
          menu_label={@path}
        >
          <:item
            id={"volume-mount-#{@idx}-edit"}
            icon="hero-pencil-square"
            on_click="start_volumes_edit"
          >
            Edit mount…
          </:item>
          <%!-- Detaching is an edit: it opens the editor without this row, and the
                save bar confirms it. Removing a mount never deletes its data. --%>
          <:item
            id={"volume-mount-#{@idx}-detach"}
            icon="hero-link-slash"
            danger
            on_click={
              JS.push("start_volumes_edit")
              |> JS.push("remove_volume", value: %{index: to_string(@idx)})
            }
          >
            Detach from {@app}…
          </:item>
        </.overflow_menu>
      </:actions>
    </.list_item>
    """
  end

  attr :vol, :map, required: true
  attr :idx, :integer, required: true
  attr :deployment, :map, required: true
  attr :app, :string, required: true
  attr :rows, :list, required: true
  attr :known_volumes, :list, required: true
  attr :kinds, :list, required: true

  defp editor_row(assigns) do
    kind = VolumeSpec.kind(assigns.vol)
    mounts = Access.effective_volumes(assigns.deployment)

    assigns =
      assign(assigns,
        kind: kind,
        path: assigns.vol["container_path"],
        new_volume: new_volume_name(assigns.vol, kind, mounts, assigns.deployment),
        left_behind: left_behind(assigns.rows, mounts, assigns.deployment)
      )

    ~H"""
    <div id={"volume-row-#{@idx}"} class="border-t border-[color:var(--line)] first:border-t-0">
      <.list_item
        id={"volume-row-#{@idx}-head"}
        tone="subtle"
        status={kind_label(@kind)}
        status_icon={if(@kind == "bind", do: "hero-folder-mini", else: "hero-circle-stack-mini")}
      >
        <:title>
          <span class="hl-mono">{if(blank?(@path), do: "New mount", else: @path)}</span>
        </:title>
        <:sub>{kind_label(@kind)}</:sub>
        <:actions>
          <.overflow_menu
            id={"volume-row-#{@idx}-menu"}
            label={"Actions for #{if(blank?(@path), do: "the new mount", else: @path)}"}
          >
            <:item
              id={"volume-row-#{@idx}-detach"}
              icon="hero-link-slash"
              danger
              on_click="remove_volume"
              phx-value-index={@idx}
            >
              Detach from {@app}…
            </:item>
          </.overflow_menu>
        </:actions>
      </.list_item>

      <div class="flex max-w-2xl flex-col gap-4 px-4 pb-4 pl-12">
        <%!-- The row posts its KIND, not its Docker mount type. Docker has two kinds of
              mount and the operator has three choices, because the two named-volume rows
              differ only in whether `source` is set — an absence, which no control can
              post. Whichever kind is chosen decides `type` and `source` together, in
              `VolumeSpec.apply_kind/1`. --%>
        <div class="hl-field">
          <span id={"volume-row-#{@idx}-kind-label"}>Kind</span>
          <div
            id={"volume-row-#{@idx}-kind"}
            class="hl-row flex-nowrap"
            role="radiogroup"
            aria-labelledby={"volume-row-#{@idx}-kind-label"}
          >
            <label
              :for={{value, label} <- @kinds}
              id={"volume-row-#{@idx}-kind-#{value}"}
              class={[
                "hl-btn hl-btn-sm hl-btn-secondary",
                @kind == value && "hl-primary",
                "has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2",
                "has-[:focus-visible]:outline-[color:var(--primary-text)]"
              ]}
            >
              <input
                type="radio"
                class="sr-only"
                name={"volumes[#{@idx}][kind]"}
                value={value}
                checked={@kind == value}
              />
              {label}
            </label>
          </div>
          <span class="hl-subtle">{kind_help(@kind, @app)}</span>
        </div>

        <%!-- MANAGED rows name nothing. The name is derived from the mount path, so the
              row shows the name it will actually get instead of an empty box: a free text
              field here read as an invitation to type one, and typing one turned the row
              into a different kind of mount without saying so. --%>
        <div :if={@kind == "managed"} class="hl-field">
          Volume
          <span id={"volume-row-#{@idx}-name"} class="hl-mono text-[color:var(--ink)]">
            {managed_volume_name(@vol, @deployment)}
          </span>
        </div>

        <%!-- SHARED rows pick an existing volume rather than spelling its name, because a
              name that does not match one on this host is not a shared volume at all —
              Docker creates an empty one under that name and the app comes up with no
              data. The row's own source is always an option, so a volume the daemon does
              not list (or did not answer for) is not dropped by rendering the form.

              Required, so the browser refuses a shared row with nothing picked. Such a
              row is indistinguishable from a managed one by the time it reaches the
              server — no name means the name is derived — so it would save as a new empty
              volume of this deployment's own rather than the shared one the operator was
              reaching for. --%>
        <label :if={@kind == "shared"} class="hl-field">
          Volume
          <select
            id={"volume-row-#{@idx}-source"}
            name={"volumes[#{@idx}][source]"}
            required
            class="hl-input hl-mono"
          >
            <option value="" selected={@vol["source"] in [nil, ""]}>Choose a volume…</option>
            <option
              :for={name <- shared_volume_options(@vol, @known_volumes)}
              value={name}
              selected={@vol["source"] == name}
            >
              {name}
            </option>
          </select>
          <span :if={@vol["borrowed"] == true} class="hl-subtle">
            Owned by another app. Detaching or re-pointing this mount leaves its data alone.
          </span>
        </label>

        <label :if={@kind == "bind"} class="hl-field">
          Host folder
          <input
            id={"volume-row-#{@idx}-source"}
            type="text"
            name={"volumes[#{@idx}][source]"}
            value={@vol["source"]}
            placeholder="/home/you/.homelab/app/data"
            class="hl-input hl-mono"
          />
        </label>

        <%!-- Carried rather than re-derived: a row is only re-decided when its name
              changes, and a form that posted nothing here would hand `save` a row that
              looks brand new. --%>
        <input
          type="hidden"
          name={"volumes[#{@idx}][borrowed]"}
          value={to_string(@vol["borrowed"] == true)}
        />
        <%!-- Whether the catalog marks the mount optional or required. Nothing here edits
              it, so it is carried like `borrowed`. --%>
        <input
          type="hidden"
          name={"volumes[#{@idx}][optional]"}
          value={to_string(@vol["optional"] == true)}
        />

        <label class="hl-field">
          Mount path
          <input
            id={"volume-row-#{@idx}-path"}
            type="text"
            name={"volumes[#{@idx}][container_path]"}
            value={@vol["container_path"]}
            placeholder="/var/www/html/storage"
            class="hl-input hl-mono"
          />
        </label>

        <.notice
          :if={@new_volume}
          id={"volume-row-#{@idx}-new-volume"}
          tone="warning"
          title={"#{@app} gets a new, empty volume"}
        >
          {@new_volume} is created for {@path}.
          <%= if @left_behind != [] do %>
            {Enum.join(@left_behind, ", ")} keeps its data and is no longer mounted.
          <% end %>
        </.notice>

        <label class="hl-field">
          Description
          <input
            id={"volume-row-#{@idx}-description"}
            type="text"
            name={"volumes[#{@idx}][description]"}
            value={@vol["description"]}
            placeholder="What it holds"
            class="hl-input"
          />
        </label>

        <%!-- The hidden input is what makes UNCHECKING work: an unchecked box posts
              nothing at all, which is indistinguishable from the field not being
              rendered. The checkbox is the control; the switch beside it is drawn from
              the row's saved state, which each change event re-renders. --%>
        <label class="flex items-center justify-between gap-4 cursor-pointer">
          <span class="hl-field">
            Read-only <span class="hl-subtle">The container can't write through it.</span>
          </span>
          <input type="hidden" name={"volumes[#{@idx}][read_only]"} value="false" />
          <input
            id={"volume-row-#{@idx}-read-only"}
            type="checkbox"
            role="switch"
            name={"volumes[#{@idx}][read_only]"}
            value="true"
            checked={@vol["read_only"] == true}
            class="peer sr-only"
          />
          <span
            class={[
              "hl-switch peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2",
              "peer-focus-visible:outline-[color:var(--primary-text)]"
            ]}
            aria-checked={to_string(@vol["read_only"] == true)}
            aria-hidden="true"
          >
          </span>
        </label>
      </div>
    </div>
    """
  end

  defp kind_label(kind) do
    {_value, label} = List.keyfind(@kinds, kind, 0)
    label
  end

  defp kind_help("managed", app), do: "A volume of #{app}'s own, named after its mount path."

  defp kind_help("shared", _app),
    do: "A volume already on this host, which other apps can mount too. Nothing is copied."

  defp kind_help("bind", _app),
    do: "A folder already on the host. The path is the host's, not the container's."

  # The line under a mount in the list: what is mounted (the volume's name, or the host
  # path for a folder), then what the stored row says about it.
  defp mount_sub(vol, deployment) do
    [
      if(VolumeSpec.bind?(vol),
        do: vol["source"] || "—",
        else: volume_source_name(vol, deployment)
      ),
      vol["borrowed"] == true && "Owned by another app",
      vol["read_only"] == true && "read-only",
      vol["description"] not in [nil, ""] && vol["description"]
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  # What is actually mounted at a row: the name it carries, or — for a managed row that
  # carries none — the name SpecBuilder will derive, through SpecBuilder itself so the
  # page cannot show a name the deployment does not use.
  defp volume_source_name(vol, deployment), do: volume_name(vol, deployment) || "—"

  defp volume_name(vol, deployment) do
    case vol["source"] do
      source when is_binary(source) and source != "" -> source
      _ -> derived_volume_name(deployment, vol["container_path"] || vol["path"])
    end
  end

  # The name a managed row will be given. Shown rather than typed, so it says which
  # volume the row mounts before the save that creates it — and it moves with the mount
  # path as the operator edits, which is the one thing about a derived name that is easy
  # to get wrong.
  defp managed_volume_name(vol, deployment) do
    derived_volume_name(deployment, vol["container_path"]) || "named after the mount path"
  end

  # The names of the named volumes the deployment mounts now, before this edit is saved.
  defp mounted_names(mounts, deployment) do
    mounts
    |> Enum.reject(&VolumeSpec.bind?/1)
    |> Enum.map(&volume_name(&1, deployment))
    |> Enum.reject(&is_nil/1)
  end

  # A managed row whose derived name is not among the volumes mounted now gets a volume
  # created for it on save — empty, because the name follows the mount path and nothing
  # moves the data of the old path into it.
  defp new_volume_name(vol, "managed", mounts, deployment) do
    path = vol["container_path"]

    with true <- absolute_path?(path),
         name when is_binary(name) <- derived_volume_name(deployment, path),
         false <- name in mounted_names(mounts, deployment) do
      name
    else
      _ -> nil
    end
  end

  defp new_volume_name(_vol, _kind, _mounts, _deployment), do: nil

  # Named volumes mounted now that no row of the edit names: saving detaches them, and
  # their data stays on the host.
  defp left_behind(rows, mounts, deployment) do
    named_by_rows =
      rows
      |> Enum.reject(&(VolumeSpec.kind(&1) == "bind"))
      |> Enum.map(&volume_name(&1, deployment))

    Enum.uniq(mounted_names(mounts, deployment) -- named_by_rows)
  end

  # One name per mount path whose rows differ from what is mounted now, in the order the
  # paths appear. Rows are compared as `VolumeSpec.normalize/1` stores them, so a field
  # the editor only displays differently (a kind with no volume picked yet) is not a change.
  defp unsaved_changes(rows, mounts) do
    before =
      Enum.group_by(mounts, &VolumeSpec.normalize(&1)["container_path"], &VolumeSpec.normalize/1)

    now =
      Enum.group_by(rows, &VolumeSpec.normalize(&1)["container_path"], &VolumeSpec.normalize/1)

    paths =
      Enum.uniq(
        Enum.map(mounts, &VolumeSpec.normalize(&1)["container_path"]) ++
          Enum.map(rows, &VolumeSpec.normalize(&1)["container_path"])
      )

    for path <- paths, Map.get(before, path) != Map.get(now, path) do
      cond do
        not Map.has_key?(now, path) -> "Detach #{path}"
        is_nil(path) -> "New mount"
        not Map.has_key?(before, path) -> "Mount #{path}"
        true -> "Edit #{path}"
      end
    end
  end

  # The host's volumes plus the one this row already names. A row whose volume the daemon
  # does not list — it was removed, or `list_volumes` failed and returned nothing — would
  # otherwise have no option to be selected on, and rendering the form would silently
  # detach it on the next save.
  defp shared_volume_options(vol, known_volumes) do
    case vol["source"] do
      source when is_binary(source) and source != "" ->
        known_volumes |> List.insert_at(0, source) |> Enum.uniq() |> Enum.sort()

      _ ->
        known_volumes
    end
  end

  defp derived_volume_name(%{tenant: %{slug: tenant_slug}, app_template: %{slug: app_slug}}, path)
       when is_binary(path) and path != "" do
    SpecBuilder.volume_name(tenant_slug, app_slug, path)
  end

  defp derived_volume_name(_deployment, _path), do: nil

  defp absolute_path?(path) when is_binary(path),
    do: String.starts_with?(path, "/") and String.trim(path) != "/"

  defp absolute_path?(_path), do: false

  defp blank?(value), do: value in [nil, ""]
end
