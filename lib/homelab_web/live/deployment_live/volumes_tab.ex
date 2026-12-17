defmodule HomelabWeb.DeploymentLive.VolumesTab do
  @moduledoc """
  The Volumes tab of a deployment: what is mounted where, and the editor that picks
  each mount's kind — a managed volume, a shared one, or a host folder.
  """
  use HomelabWeb, :html

  alias Homelab.Deployments.Access
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Deployments.VolumeSpec

  attr :deployment, :map, required: true
  attr :volumes_edit_mode, :boolean, required: true
  attr :volumes_rows, :list, required: true
  attr :known_volumes, :list, required: true

  def tab(assigns) do
    ~H"""
    <div id="volumes-tab" class="rounded-lg bg-base-100 border border-base-content/5 overflow-hidden">
      <div class="px-4 py-3 border-b border-base-content/5 flex items-center justify-between">
        <h3 class="text-sm font-semibold text-base-content">Volumes</h3>
        <button
          :if={!@volumes_edit_mode}
          id="volumes-edit"
          type="button"
          phx-click="start_volumes_edit"
          class="text-xs text-primary hover:underline cursor-pointer"
        >
          Edit
        </button>
        <button
          :if={@volumes_edit_mode}
          id="volumes-cancel"
          type="button"
          phx-click="cancel_volumes_edit"
          class="text-xs text-base-content/50 hover:underline cursor-pointer"
        >
          Cancel
        </button>
      </div>
      <div class="p-4">
        <.form
          :if={@volumes_edit_mode}
          for={%{}}
          as={:volumes}
          id="volumes-form"
          phx-change="volumes_changed"
          phx-submit="save_volumes"
          class="space-y-3"
        >
          <div
            :for={{vol, idx} <- Enum.with_index(@volumes_rows)}
            id={"volume-row-#{idx}"}
            class="flex items-center gap-2"
          >
            <%!-- The row posts its KIND, not its Docker mount type. Docker has two
                  kinds of mount and the operator has three choices, because the two
                  named-volume rows differ only in whether `source` is set — an
                  absence, which no control can post. Whichever kind is chosen decides
                  `type` and `source` together, in `VolumeSpec.apply_kind/1`. --%>
            <select
              name={"volumes[#{idx}][kind]"}
              class="w-36 rounded-lg bg-base-200 border-0 text-xs py-1.5 px-2"
            >
              <option value="managed" selected={VolumeSpec.kind(vol) == "managed"}>
                Managed
              </option>
              <option value="shared" selected={VolumeSpec.kind(vol) == "shared"}>
                Shared volume
              </option>
              <option value="bind" selected={VolumeSpec.kind(vol) == "bind"}>Folder</option>
            </select>
            <%!-- MANAGED rows name nothing. The name is derived from the mount path,
                  so the row shows the name it will actually get instead of an empty
                  box: a free text field here read as an invitation to type one, and
                  typing one turned the row into a different kind of mount without
                  saying so. --%>
            <div
              :if={VolumeSpec.kind(vol) == "managed"}
              class="flex-1 min-w-0 truncate rounded-lg bg-base-200/60 text-xs font-mono py-1.5 px-2 text-base-content/50"
              title="Docker owns this volume and it is named after the mount path"
            >
              {managed_volume_name(vol, @deployment)}
            </div>
            <%!-- SHARED rows pick an existing volume rather than spelling its name,
                  because a name that does not match one on this host is not a shared
                  volume at all — Docker creates an empty one under that name and the
                  app comes up with no data. The row's own source is always an option,
                  so a volume the daemon does not list (or did not answer for) is not
                  dropped by rendering the form. --%>
            <%!-- Required, so the browser refuses a shared row with nothing picked.
                  Such a row is indistinguishable from a managed one by the time it
                  reaches the server — no name means the name is derived — so it would
                  save as a new empty volume of this deployment's own rather than the
                  shared one the operator was reaching for. --%>
            <select
              :if={VolumeSpec.kind(vol) == "shared"}
              name={"volumes[#{idx}][source]"}
              required
              class="flex-1 min-w-0 rounded-lg bg-base-200 border-0 text-xs font-mono py-1.5 px-2"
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
              value={vol["source"]}
              placeholder="/home/you/.homelab/app/data"
              class="flex-1 min-w-0 rounded-lg bg-base-200 border-0 text-xs font-mono py-1.5 px-2"
            />
            <%!-- Carried rather than re-derived: a row is only re-decided when its
                  name changes, and a form that posted nothing here would hand `save`
                  a row that looks brand new. --%>
            <input
              type="hidden"
              name={"volumes[#{idx}][borrowed]"}
              value={to_string(vol["borrowed"] == true)}
            />
            <span class="text-[10px] text-base-content/40">→</span>
            <input
              type="text"
              name={"volumes[#{idx}][container_path]"}
              value={vol["container_path"]}
              placeholder="/var/www/html/storage"
              class="flex-1 rounded-lg bg-base-200 border-0 text-xs font-mono py-1.5 px-2"
            />
            <input
              :if={VolumeSpec.kind(vol) != "bind"}
              type="text"
              name={"volumes[#{idx}][description]"}
              value={vol["description"]}
              placeholder="what it holds (optional)"
              class="w-40 rounded-lg bg-base-200 border-0 text-xs py-1.5 px-2 text-base-content/60"
            />
            <%!-- The hidden input is what makes UNCHECKING work: an unchecked box
                  posts nothing at all, which is indistinguishable from the field not
                  being rendered. --%>
            <label
              class="flex items-center gap-1.5 text-[11px] text-base-content/60 whitespace-nowrap"
              title="Mount read-only — the container cannot write through it"
            >
              <input type="hidden" name={"volumes[#{idx}][read_only]"} value="false" />
              <input
                type="checkbox"
                name={"volumes[#{idx}][read_only]"}
                value="true"
                checked={vol["read_only"] == true}
                class="rounded border-base-content/20"
              /> read-only
            </label>
            <button
              type="button"
              phx-click="remove_volume"
              phx-value-index={idx}
              class="p-1.5 text-base-content/40 hover:text-error cursor-pointer"
              aria-label={"Remove volume #{vol["container_path"]}"}
            >
              <.icon name="hero-trash" class="size-3.5" />
            </button>
          </div>

          <p
            :if={
              @known_volumes == [] and
                Enum.any?(@volumes_rows, &(VolumeSpec.kind(&1) == "shared"))
            }
            class="text-[11px] text-base-content/50"
          >
            This host reported no volumes, so a shared row can only keep the volume it
            already names.
          </p>

          <button
            id="volumes-add"
            type="button"
            phx-click="add_volume"
            class="text-xs text-primary hover:underline cursor-pointer"
          >
            + Add volume
          </button>

          <div class="rounded-lg bg-warning/10 border border-warning/20 px-3 py-2">
            <p class="text-[11px] text-base-content/70 leading-snug">
              <strong>Managed</strong>
              — Docker owns the data in a volume of this deployment's own, named after the
              mount path. That name is shown, not typed, so <strong>changing the mount path
              does not move the data</strong>: it mounts a new, empty volume under the new
              name and leaves the old one behind.
            </p>
            <p class="text-[11px] text-base-content/70 leading-snug">
              <strong>Shared volume</strong>
              — an existing volume on this host, picked from the list. Any volume can go into
              any deployment, which is how one media library serves several apps. Switching a
              row to a different volume does not copy anything; it mounts the other one.
            </p>
            <p class="text-[11px] text-base-content/70 leading-snug">
              <strong>Folder</strong>
              — mounts a host directory you already have; this is how the pre-homelab stack
              works. The path is on the <em>host</em>, not inside this container.
            </p>
            <p class="text-[11px] text-base-content/70 leading-snug">
              Saving recreates the container. Removing a row detaches the volume; it does
              not delete it.
            </p>
            <p
              :if={Enum.any?(@volumes_rows, &(&1["borrowed"] == true))}
              class="text-[11px] text-base-content/70 leading-snug"
            >
              <strong>Borrowed</strong>
              — a volume another deployment owns. Pointing the row somewhere else leaves
              that data untouched, and so does removing the row.
            </p>
          </div>

          <.button
            id="volumes-save"
            type="submit"
            label="Save"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium"
          />
        </.form>

        <table :if={!@volumes_edit_mode} id="volumes-table" class="w-full text-sm">
          <thead>
            <tr class="border-b border-base-content/10">
              <th class="text-left py-2 font-medium text-base-content/70">Name</th>
              <th class="text-left py-2 font-medium text-base-content/70">Mount path</th>
            </tr>
          </thead>
          <tbody>
            <%!-- The name column read `description || container_path`, and a volume
                  whose description is "" — which is every volume the wizard and the
                  storage page write — took the empty string, since "" is truthy. The
                  column was blank for every row on the page. It now says what is
                  actually mounted: the volume's name, or the host path for a folder
                  mount, deriving the name the same way SpecBuilder will when the row
                  does not carry one. --%>
            <tr
              :for={vol <- Access.effective_volumes(@deployment)}
              class="border-b border-base-content/5"
            >
              <td class="py-2 font-mono text-base-content/70">
                {volume_source_name(vol, @deployment)}
                <span
                  :if={vol["borrowed"] == true}
                  class="ml-2 font-sans text-xs text-warning/70"
                  title="This deployment does not own this data — removing the row detaches it, it does not delete it"
                >
                  borrowed
                </span>
                <span
                  :if={vol["description"] not in [nil, ""]}
                  class="ml-2 font-sans text-xs text-base-content/40"
                >
                  {vol["description"]}
                </span>
              </td>
              <td class="py-2 font-mono text-base-content">
                {vol["container_path"] || vol["target"] || "—"}
                <span
                  :if={vol["read_only"] == true}
                  class="ml-2 font-sans text-xs text-base-content/40"
                  title="The container cannot write through this mount"
                >
                  read-only
                </span>
              </td>
            </tr>
          </tbody>
        </table>
        <p
          :if={!@volumes_edit_mode and Access.effective_volumes(@deployment) == []}
          id="volumes-empty"
          class="text-sm text-base-content/50 py-4"
        >
          No volumes configured.
        </p>
      </div>
    </div>
    """
  end

  # What is actually mounted at a row: the name it carries, or — for a managed row that
  # carries none — the name SpecBuilder will derive, through SpecBuilder itself so the
  # page cannot show a name the deployment does not use.
  defp volume_source_name(vol, deployment) do
    case vol["source"] do
      source when is_binary(source) and source != "" -> source
      _ -> derived_volume_name(deployment, vol["container_path"] || vol["path"]) || "—"
    end
  end

  # The name a managed row will be given. Shown rather than typed, so it says which
  # volume the row mounts before the save that creates it — and it moves with the mount
  # path as the operator edits, which is the one thing about a derived name that is easy
  # to get wrong.
  defp managed_volume_name(vol, deployment) do
    derived_volume_name(deployment, vol["container_path"]) || "named after the mount path"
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
end
