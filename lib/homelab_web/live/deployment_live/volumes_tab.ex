defmodule HomelabWeb.DeploymentLive.VolumesTab do
  @moduledoc """
  The Volumes tab of a deployment: what is mounted where, whether its backups hold it, and
  the editor that picks each mount's kind — a managed volume, a shared one, or a host
  folder.
  """
  use HomelabWeb, :html

  import HomelabWeb.BackupComponents, only: [recovery_key_notice: 1]

  alias Homelab.Backups.{Failure, Mount}
  alias Homelab.Deployments.Access
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Deployments.VolumeSpec
  alias Phoenix.LiveView.JS

  @kinds [{"managed", "Managed"}, {"shared", "Shared volume"}, {"bind", "Folder"}]

  attr :admin?, :boolean, required: true, doc: "whether the viewer may edit the mounts"
  attr :deployment, :map, required: true

  attr :backup_mounts, :list,
    required: true,
    doc: "what the app's backups do with each mount (`Homelab.Backups.mount_coverage/1`)"

  attr :key_problem, :any,
    required: true,
    doc: "why no app is protected (`Homelab.Backups.Keys.unconfirmed/0`), or nil"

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
    backups = Map.new(assigns.backup_mounts, &{&1.path, &1})

    indexed =
      for {vol, idx} <- Enum.with_index(mounts),
          do: {vol, idx, backups[VolumeSpec.normalize(vol)["container_path"]]}

    {binds, named} = Enum.split_with(indexed, fn {vol, _, _} -> VolumeSpec.bind?(vol) end)
    {files, folders} = Enum.split_with(binds, &match?({_, _, %{kind: :file}}, &1))

    assigns =
      assign(assigns,
        app: assigns.deployment.app_template.name,
        mount_count: length(mounts),
        named: named,
        folders: folders,
        files: files,
        inside: Enum.group_by(assigns.backup_mounts, & &1.inside),
        questions: Enum.filter(assigns.backup_mounts, & &1.question),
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
        <.recovery_key_notice
          :if={@key_problem && Enum.any?(@backup_mounts, &(&1.state != :not_backed_up))}
          id="volumes-recovery-key"
          reason={@key_problem}
          admin?={@admin?}
        />

        <.question
          :for={{mount, i} <- Enum.with_index(@questions)}
          id={"volumes-question-#{i}"}
          admin?={@admin?}
          mount={mount}
        />

        <section :if={@named != []} id="volumes-named">
          <.section_heading title="Volumes">
            <:actions>
              <span id="volumes-named-count" class="hl-subtle">{protected_count(@named)}</span>
            </:actions>
          </.section_heading>
          <.item_list id="volumes-named-list">
            <.mount_row
              :for={{vol, idx, backup} <- @named}
              admin?={@admin?}
              vol={vol}
              idx={idx}
              backup={backup}
              deployment={@deployment}
              app={@app}
            />
          </.item_list>
        </section>

        <section :if={@folders != []} id="volumes-folders">
          <.section_heading title="Host folders">
            <:actions>
              <span id="volumes-folders-count" class="hl-subtle">
                {protected_count(@folders)}
              </span>
            </:actions>
          </.section_heading>
          <.item_list id="volumes-folders-list">
            <%= for {vol, idx, backup} <- @folders do %>
              <.mount_row
                admin?={@admin?}
                vol={vol}
                idx={idx}
                backup={backup}
                deployment={@deployment}
                app={@app}
              />
              <.inside_row
                :for={{mount, i} <- Enum.with_index(inside(@inside, backup))}
                id={"volume-mount-#{idx}-inside-#{i}"}
                admin?={@admin?}
                mount={mount}
              />
            <% end %>
          </.item_list>
        </section>

        <%!-- One state for all of them: they are small, and go into the archive together. --%>
        <section :if={@files != []} id="volumes-files">
          <.section_heading title="Host files">
            <:actions>
              <span class="hl-row gap-4 text-xs leading-4">
                <span id="volumes-files-count" class="hl-subtle">
                  {length(@files)} {if length(@files) == 1, do: "file", else: "files"}
                </span>
                <.backup_state id="volumes-files-state" state={files_state(@files)} />
              </span>
            </:actions>
          </.section_heading>
          <.item_list id="volumes-files-list">
            <.mount_row
              :for={{vol, idx, backup} <- @files}
              admin?={@admin?}
              vol={vol}
              idx={idx}
              backup={backup}
              state?={false}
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

  attr :id, :string, required: true
  attr :admin?, :boolean, required: true
  attr :mount, :map, required: true, doc: "a mount with a `question`"

  # What HIAB found behind a mount that it cannot judge, with the two ways to settle it.
  # Mounting a missing share or disk again settles it as well: the next backup sees it.
  defp question(assigns) do
    assigns =
      assign(assigns,
        summary: Failure.describe(Mount.failure(assigns.mount.question)).summary,
        remount?: assigns.mount.question.question != :unknown_filesystem
      )

    ~H"""
    <.notice id={@id} tone="warning" title={"Should #{@mount.path} be backed up?"}>
      {@summary} Backups of this app fail until this is settled.
      <span :if={@remount?}>If something should be mounted there, mount it and back up again.</span>
      <span :if={@admin?} class="hl-row mt-3 flex-wrap">
        <button
          id={"#{@id}-confirm"}
          type="button"
          class="hl-btn hl-btn-sm hl-btn-secondary"
          phx-click="confirm_mount"
          phx-value-path={@mount.path}
        >
          {confirm_label(@mount.question.question)}
        </button>
        <button
          id={"#{@id}-leave-out"}
          type="button"
          class="hl-btn hl-btn-sm hl-btn-secondary"
          phx-click="set_mount_backed_up"
          phx-value-path={@mount.path}
          phx-value-backed_up="false"
        >
          Leave it out of backups
        </button>
      </span>
    </.notice>
    """
  end

  defp confirm_label(:unknown_filesystem), do: "It's on this host's disk"
  defp confirm_label(:changed), do: "It's on this host's disk now"
  defp confirm_label(:gone), do: "It's gone for good"

  attr :id, :string, default: nil
  attr :state, :atom, required: true

  defp backup_state(assigns) do
    {tone, word} = state_words(assigns.state)
    assigns = assign(assigns, tone: tone, word: word)

    ~H"""
    <.state id={@id} tone={@tone}>{@word}</.state>
    """
  end

  defp state_words(:protected), do: {"success", "Protected"}
  defp state_words(:action_needed), do: {"warning", "Action needed"}
  defp state_words(:not_backed_up), do: {"subtle", "Not backed up"}
  defp state_words(:never_succeeded), do: {"error", "Never succeeded"}
  defp state_words(:unprotected), do: {"error", "Unprotected"}
  defp state_words(:unchecked), do: {"warning", "Could not be checked"}

  defp protected_count(rows) do
    protected = Enum.count(rows, &match?({_vol, _idx, %{state: :protected}}, &1))
    "#{protected} of #{length(rows)} protected"
  end

  # The state that most needs attention, of the files that are to be backed up.
  defp files_state(files) do
    states = for {_vol, _idx, %{state: state}} <- files, do: state

    Enum.find(
      [:action_needed, :never_succeeded, :unprotected, :unchecked, :protected],
      :not_backed_up,
      &(&1 in states)
    )
  end

  defp inside(_inside, nil), do: []
  defp inside(inside, %{path: path}), do: Map.get(inside, path, [])

  attr :id, :string, required: true
  attr :admin?, :boolean, required: true
  attr :mount, :map, required: true

  # A share or a disk the host has mounted inside one of the app's folders. The app's
  # settings have nothing to edit or detach there.
  defp inside_row(assigns) do
    ~H"""
    <.list_item id={@id} tone="subtle" status="Folder" status_icon="hero-folder-mini">
      <:title><span class="hl-mono">{@mount.path}</span></:title>
      <:sub>{inside_sub(@mount)}</:sub>
      <:meta><.backup_state id={"#{@id}-state"} state={@mount.state} /></:meta>
      <:actions :if={@admin?}>
        <%!-- As wide as the menu button, so the states line up down the list. --%>
        <span :if={!choosable?(@mount)} class="block w-8"></span>
        <.overflow_menu
          :if={choosable?(@mount)}
          id={"#{@id}-menu"}
          label={"Actions for #{@mount.path}"}
          menu_label={@mount.path}
        >
          <:item
            id={"#{@id}-backup"}
            icon={choice_icon(@mount)}
            on_click="set_mount_backed_up"
            phx-value-path={@mount.path}
            phx-value-backed_up={to_string(@mount.reason == :left_out)}
          >
            {choice_label(@mount)}
          </:item>
        </.overflow_menu>
      </:actions>
    </.list_item>
    """
  end

  # A share, another app's volume, or what is only in memory is never backed up, so there
  # is nothing to choose.
  defp choosable?(nil), do: false
  defp choosable?(%{state: :not_backed_up, reason: reason}), do: reason == :left_out
  defp choosable?(_mount), do: true

  defp choice_label(%{reason: :left_out}), do: "Include in backups"
  defp choice_label(_mount), do: "Leave out of backups"

  defp choice_icon(%{reason: :left_out}), do: "hero-archive-box"
  defp choice_icon(_mount), do: "hero-archive-box-x-mark"

  attr :admin?, :boolean, required: true
  attr :vol, :map, required: true
  attr :idx, :integer, required: true
  attr :backup, :map, required: true, doc: "the mount's entry in `backup_mounts`, or nil"
  attr :state?, :boolean, default: true, doc: "whether the row shows its own backup state"
  attr :deployment, :map, required: true
  attr :app, :string, required: true

  defp mount_row(assigns) do
    path = VolumeSpec.normalize(assigns.vol)["container_path"]
    {word, icon} = mount_word(assigns.vol, assigns.backup)

    assigns =
      assign(assigns,
        word: word,
        icon: icon,
        path: path,
        sub: mount_sub(assigns.vol, assigns.backup, assigns.deployment)
      )

    ~H"""
    <.list_item id={"volume-mount-#{@idx}"} tone="subtle" status={@word} status_icon={@icon}>
      <:title><span class="hl-mono">{@path || "—"}</span></:title>
      <:sub>{@sub}</:sub>
      <:meta :if={@state? and @backup}>
        <.backup_state id={"volume-mount-#{@idx}-state"} state={@backup.state} />
      </:meta>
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
          <:item
            :if={choosable?(@backup)}
            id={"volume-mount-#{@idx}-backup"}
            icon={choice_icon(@backup)}
            on_click="set_mount_backed_up"
            phx-value-path={@path}
            phx-value-backed_up={to_string(@backup.reason == :left_out)}
          >
            {choice_label(@backup)}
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

  defp mount_word(vol, backup) do
    cond do
      not VolumeSpec.bind?(vol) -> {"Volume", "hero-circle-stack-mini"}
      match?(%{kind: :file}, backup) -> {"File", "hero-document-mini"}
      true -> {"Folder", "hero-folder-mini"}
    end
  end

  # The line under a mount in the list: what is mounted (the volume's name, or the host
  # path for a folder), then what the stored row says about it and why a backup leaves it
  # out.
  defp mount_sub(vol, backup, deployment) do
    [
      if(VolumeSpec.bind?(vol),
        do: vol["source"] || "—",
        else: volume_source_name(vol, deployment)
      ),
      vol["borrowed"] == true && "Owned by another app",
      backup && reason_words(backup.reason),
      vol["read_only"] == true && "read-only",
      vol["description"] not in [nil, ""] && vol["description"]
    ]
    |> join_facts()
  end

  defp inside_sub(mount),
    do: join_facts([mount.source, "Inside #{mount.inside}", reason_words(mount.reason)])

  defp join_facts(facts), do: facts |> Enum.filter(&is_binary/1) |> Enum.join(" · ")

  defp reason_words(:left_out), do: "Left out of backups"
  defp reason_words(:network), do: "Network share"
  defp reason_words(:memory), do: "In memory"
  defp reason_words(:not_files), do: "Not a file or folder"
  # The row says whose it is.
  defp reason_words(:borrowed), do: nil
  defp reason_words(nil), do: nil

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
