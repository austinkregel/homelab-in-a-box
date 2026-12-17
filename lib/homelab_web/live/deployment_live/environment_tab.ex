defmodule HomelabWeb.DeploymentLive.EnvironmentTab do
  @moduledoc """
  The Environment tab of a deployment: the variables the container runs with, secrets
  masked, and the editor that adds, changes and removes them.
  """
  use HomelabWeb, :html

  attr :deployment, :map, required: true
  attr :env_edit_mode, :boolean, required: true
  attr :env_form, :any, required: true
  attr :env_rows, :list, required: true
  attr :revealed_env, :any, required: true

  def tab(assigns) do
    ~H"""
    <div
      id="environment-tab"
      class="rounded-lg bg-base-100 border border-base-content/5 overflow-hidden"
    >
      <div class="flex items-center justify-between px-4 py-3 border-b border-base-content/5">
        <h3 class="text-sm font-semibold text-base-content">Environment variables</h3>
        <%= if @env_edit_mode do %>
          <div class="flex gap-2">
            <button
              id="env-cancel"
              type="button"
              phx-click="cancel_env_edit"
              class="px-3 py-1.5 rounded-lg text-sm text-base-content/70 hover:bg-base-200 transition-colors"
            >
              Cancel
            </button>
            
    <!-- Associated with #env-form by id, not by nesting: this button lives in the section
         header and the inputs live in the card body below it. As a bare `phx-click` it
         submitted no inputs at all, and the handler read that as "zero variables" and
         deleted every one of them. -->
            <button
              id="env-header-save"
              type="submit"
              form="env-form"
              class="px-3 py-1.5 rounded-lg bg-primary text-primary-content text-sm font-medium"
            >
              Save
            </button>
          </div>
        <% else %>
          <button
            id="env-edit"
            type="button"
            phx-click="start_env_edit"
            class="px-3 py-1.5 rounded-lg bg-primary/10 text-primary text-sm font-medium hover:bg-primary/20 transition-colors"
          >
            Edit
          </button>
        <% end %>
      </div>
      <div class="p-4">
        <%= if @env_edit_mode && @env_form do %>
          <.form
            for={@env_form}
            id="env-form"
            phx-change="env_change"
            phx-submit="save_env"
            class="space-y-3"
          >
            <!-- Proof that a submission actually happened. Deleting every row leaves the
                 form with no `env[...]` inputs, so a legitimate "clear them all" is
                 indistinguishable from a control that submitted nothing — unless the form
                 says so itself. -->
            <input type="hidden" name="env_submitted" value="1" />
            <div :for={{row, idx} <- Enum.with_index(@env_rows)} class="flex items-center gap-2">
              <input
                type="text"
                name={"env[#{idx}][key]"}
                value={row["key"]}
                placeholder="VARIABLE"
                class="w-2/5 rounded-lg bg-base-200 border-0 text-sm font-mono text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
              />
              <.secret_input
                name={"env[#{idx}][value]"}
                value={row["value"]}
                secret={secret_key?(row["key"])}
                revealed={MapSet.member?(@revealed_env, idx)}
                toggle="toggle_env_visibility"
                toggle_value={idx}
                field_label={row["key"]}
                placeholder="value"
                wrapper_class="flex-1"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
              />
              <button
                type="button"
                phx-click="remove_env_var"
                phx-value-index={idx}
                class="p-2 text-base-content/40 hover:text-error cursor-pointer"
                aria-label={"Remove #{row["key"]}"}
              >
                <.icon name="hero-trash" class="size-4" />
              </button>
            </div>

            <button
              id="env-add-var"
              type="button"
              phx-click="add_env_var"
              class="text-xs text-primary hover:underline cursor-pointer"
            >
              + Add variable
            </button>

            <p class="text-[11px] text-base-content/40">
              Saving recreates the container. A variable compiled into a frontend
              bundle at build time (e.g. <code>VITE_*</code>) cannot be changed here.
            </p>

            <.button
              id="env-save"
              type="submit"
              label="Save"
              class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium"
            />
          </.form>
        <% else %>
          <table id="env-table" class="w-full text-sm">
            <thead>
              <tr class="border-b border-base-content/10">
                <th class="text-left py-2 font-medium text-base-content/70">Variable</th>
                <th class="text-left py-2 font-medium text-base-content/70">Value</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{key, val} <- merged_env(@deployment)}
                id={"env-var-#{key}"}
                class="border-b border-base-content/5"
              >
                <td class="py-2 font-mono text-base-content/70">{key}</td>
                <td class="py-2 font-mono text-base-content">
                  {if secret_key?(key), do: Homelab.SecretKeys.mask(), else: val}
                </td>
              </tr>
            </tbody>
          </table>
        <% end %>
      </div>
    </div>
    """
  end

  @doc """
  The variables the container runs with: the template's defaults with the deployment's
  overrides on top. The editor opens on the same map the table shows.
  """
  def merged_env(deployment) do
    template = deployment.app_template
    base = template.default_env || %{}
    overrides = deployment.env_overrides || %{}
    Map.merge(base, overrides)
  end

  # Shared with the wizard and the API serializer, so a variable is masked on all of them
  # or none. See `Homelab.SecretKeys`.
  defp secret_key?(key), do: Homelab.SecretKeys.sensitive?(key)
end
