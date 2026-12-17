defmodule HomelabWeb.DeploymentLive.EnvironmentTab do
  @moduledoc """
  The Environment tab of a deployment: the variables the container runs with, secrets
  masked, and the editor that adds, changes and removes them.
  """
  use HomelabWeb, :html

  attr :admin?, :boolean, required: true, doc: "whether the viewer may edit the variables"
  attr :deployment, :map, required: true
  attr :env_edit_mode, :boolean, required: true
  attr :env_form, :any, required: true
  attr :env_rows, :list, required: true
  attr :revealed_env, :any, required: true

  def tab(assigns) do
    env = merged_env(assigns.deployment)

    assigns =
      assigns
      |> assign(:env, Enum.sort_by(env, fn {key, _value} -> key end))
      |> assign(:secret_count, Enum.count(env, fn {key, _value} -> secret_key?(key) end))
      |> assign(:changes, unsaved_changes(env, assigns.env_rows, assigns.env_edit_mode))

    ~H"""
    <div id="environment-tab" class="flex flex-col gap-6">
      <.page_header id="env-header" title="Environment">
        <:fact>{count_label(length(@env), "variable")}</:fact>
        <:fact>{count_label(@secret_count, "secret")}</:fact>
        <:actions :if={@admin?}>
          <%= if @env_edit_mode do %>
            <button
              id="env-add-var"
              type="button"
              phx-click="add_env_var"
              class="hl-btn hl-btn-secondary"
            >
              <.icon name="hero-plus" class="hl-icon size-4" />Add variable
            </button>
            <%!-- With nothing unsaved the save bar is hidden, so leaving the editor lives
                 here; once there are changes, the save bar's Discard takes this id. --%>
            <button
              :if={@changes == []}
              id="env-cancel"
              type="button"
              phx-click="cancel_env_edit"
              class="hl-btn"
            >
              Cancel
            </button>
          <% else %>
            <button
              id="env-edit"
              type="button"
              phx-click="start_env_edit"
              class="hl-btn hl-btn-secondary"
            >
              <.icon name="hero-pencil-square" class="hl-icon size-4" />Edit
            </button>
          <% end %>
        </:actions>
      </.page_header>

      <%= if @env_edit_mode && @env_form do %>
        <.form
          for={@env_form}
          id="env-form"
          phx-change="env_change"
          phx-submit="save_env"
          class="flex flex-col gap-4"
        >
          <%!-- Proof that a submission actually happened. Deleting every row leaves the
               form with no `env[...]` inputs, so a legitimate "clear them all" is
               indistinguishable from a control that submitted nothing, unless the form
               says so itself. --%>
          <input type="hidden" name="env_submitted" value="1" />
          <.table_well
            id="env-rows"
            rows={Enum.with_index(@env_rows)}
            row_id={fn {_row, idx} -> "env-row-#{idx}" end}
          >
            <:col :let={{row, idx}} label="Variable">
              <input
                id={"env-key-#{idx}"}
                type="text"
                name={"env[#{idx}][key]"}
                value={row["key"]}
                placeholder="VARIABLE"
                aria-label="Variable name"
                class="hl-input hl-mono"
              />
            </:col>
            <:col :let={{row, idx}} label="Value">
              <.secret_input
                id={"env-value-#{idx}"}
                name={"env[#{idx}][value]"}
                value={row["value"]}
                secret={secret_key?(row["key"])}
                revealed={MapSet.member?(@revealed_env, idx)}
                toggle="toggle_env_visibility"
                toggle_value={idx}
                field_label={row["key"]}
                placeholder="value"
                aria-label={"#{variable_name(row)} value"}
                class="hl-input hl-mono"
              />
            </:col>
            <:action :let={{row, idx}}>
              <.overflow_menu id={"env-row-#{idx}-menu"} label={"Actions for #{variable_name(row)}"}>
                <:item
                  id={"env-remove-#{idx}"}
                  icon="hero-trash"
                  danger
                  on_click="remove_env_var"
                  phx-value-index={idx}
                >
                  Remove {variable_name(row)}
                </:item>
              </.overflow_menu>
            </:action>
          </.table_well>

          <p class="hl-subtle">
            A variable compiled into a frontend bundle at build time (e.g. <code class="hl-mono">VITE_*</code>)
            cannot be changed here.
          </p>

          <%!-- `Layouts.app`'s footer slot belongs to the page, not to this tab, so the bar
               stays pinned to the bottom of the scrolling page from here. Its Save names
               `#env-form` so it submits the rows wherever the bar is rendered. --%>
          <div :if={@changes != []} class="sticky bottom-0">
            <.savebar id="env-savebar" changes={@changes}>
              <:consequence>
                <.pill tone="warning">Recreates the container</.pill>
              </:consequence>
              <:actions>
                <button id="env-cancel" type="button" phx-click="cancel_env_edit" class="hl-btn">
                  Discard
                </button>
                <.button
                  id="env-save"
                  type="submit"
                  form="env-form"
                  label="Save"
                  class="hl-btn hl-btn-primary"
                />
              </:actions>
            </.savebar>
          </div>
        </.form>
      <% else %>
        <.table_well
          :if={@env != []}
          id="env-table"
          rows={@env}
          row_id={fn {key, _value} -> "env-var-#{key}" end}
        >
          <:col :let={{key, _value}} label="Variable" mono>{key}</:col>
          <:col :let={{key, value}} label="Value" mono>
            {if secret_key?(key), do: Homelab.SecretKeys.mask(), else: value}
          </:col>
        </.table_well>
        <.empty_state
          :if={@env == []}
          id="env-empty"
          icon="hero-variable"
          title="No environment variables"
        >
          Edit to add the first one.
        </.empty_state>
      <% end %>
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

  # What saving the editor's rows would change, one name per variable, in key order. It
  # reads the rows the way the save does: a blank key is dropped, a key is trimmed, and a
  # repeated key keeps its last value.
  defp unsaved_changes(_env, _rows, false), do: []

  defp unsaved_changes(env, rows, true) do
    saved = Map.new(env, fn {key, value} -> {key, to_string(value)} end)

    edited =
      rows
      |> Enum.reject(fn row -> String.trim(row["key"] || "") == "" end)
      |> Map.new(fn row -> {String.trim(row["key"]), row["value"] || ""} end)

    (Map.keys(saved) ++ Map.keys(edited))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      case {Map.fetch(saved, key), Map.fetch(edited, key)} do
        {:error, {:ok, _}} -> ["#{key} added"]
        {{:ok, _}, :error} -> ["#{key} removed"]
        {{:ok, same}, {:ok, same}} -> []
        {{:ok, _}, {:ok, _}} -> ["#{key} changed"]
      end
    end)
  end

  defp variable_name(row) do
    case String.trim(row["key"] || "") do
      "" -> "new variable"
      key -> key
    end
  end

  defp count_label(1, noun), do: "1 #{noun}"
  defp count_label(count, noun), do: "#{count} #{noun}s"

  # Shared with the wizard and the API serializer, so a variable is masked on all of them
  # or none. See `Homelab.SecretKeys`.
  defp secret_key?(key), do: Homelab.SecretKeys.sensitive?(key)
end
