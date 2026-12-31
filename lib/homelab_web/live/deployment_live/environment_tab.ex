defmodule HomelabWeb.DeploymentLive.EnvironmentTab do
  @moduledoc """
  The Environment tab of a deployment: the variables its container is given, and the editor
  that adds, changes and removes them.

  The value of a secret is only on the page after an administrator asked to see it.
  """
  use HomelabWeb, :html

  alias HomelabWeb.DeploymentLive.EnvEditor

  attr :admin?, :boolean, required: true, doc: "whether the viewer may edit the variables"

  attr :variables, :list,
    required: true,
    doc: "the saved variables, from `Homelab.Deployments.Environment.rows/1`"

  attr :revealed, :map, required: true, doc: "the values that were asked for, by variable"
  attr :editor, :any, required: true, doc: "`EnvEditor` while editing, otherwise nil"

  attr :confirm, :map,
    default: nil,
    doc: "the change to a variable HIAB set that waits for a confirmation"

  def tab(assigns) do
    assigns =
      assigns
      |> assign(:secret_count, Enum.count(assigns.variables, & &1.secret))
      |> assign(:changes, if(assigns.editor, do: EnvEditor.labels(assigns.editor), else: []))

    ~H"""
    <div id="environment-tab" class="flex flex-col gap-6">
      <.page_header id="env-header" title="Environment">
        <:fact>{count_label(length(@variables), "variable")}</:fact>
        <:fact>{count_label(@secret_count, "secret")}</:fact>
        <:actions :if={@admin?}>
          <%= if @editor do %>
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

      <%= if @editor do %>
        <.editor editor={@editor} changes={@changes} />
      <% else %>
        <.table_well
          :if={@variables != []}
          id="env-table"
          rows={@variables}
          row_id={fn row -> "env-var-#{row.key}" end}
        >
          <:col :let={row} label="Variable" mono>{row.key}</:col>
          <:col :let={row} label="Value" mono>
            <.saved_value row={row} shown={@revealed[row.key]} admin?={@admin?} />
          </:col>
          <:col :let={row} label="From"><.origin row={row} /></:col>
          <:col :let={row} label="Secret">{if row.secret, do: "Secret"}</:col>
        </.table_well>
        <.empty_state
          :if={@variables == []}
          id="env-empty"
          icon="hero-variable"
          title="No environment variables"
        >
          Edit to add the first one.
        </.empty_state>
      <% end %>

      <.confirm_dialog :if={@confirm} confirm={@confirm} />
    </div>
    """
  end

  attr :row, :map, required: true
  attr :shown, :string, default: nil
  attr :admin?, :boolean, required: true

  defp saved_value(assigns) do
    ~H"""
    <%= cond do %>
      <% not @row.readable? -> %>
        <.pill tone="error">Cannot be read</.pill>
      <% @row.secret -> %>
        <div class="hl-row flex-nowrap">
          <span class="whitespace-pre-wrap break-all">{@shown || Homelab.SecretKeys.mask()}</span>
          <button
            :if={@admin?}
            id={"env-show-#{@row.key}"}
            type="button"
            phx-click="toggle_saved_env"
            phx-value-key={@row.key}
            aria-pressed={to_string(@shown != nil)}
            aria-label={"#{if @shown, do: "Hide", else: "Show"} #{@row.key}"}
            class="hl-btn hl-btn-icon"
          >
            <.icon
              name={if @shown, do: "hero-eye-slash", else: "hero-eye"}
              class="hl-icon size-4"
            />
          </button>
        </div>
      <% true -> %>
        <span class="whitespace-pre-wrap break-all">{@row.value}</span>
    <% end %>
    """
  end

  attr :row, :map, required: true

  defp origin(assigns) do
    ~H"""
    {origin_label(@row.from)}
    <div :if={@row.default && @row.default != @row.value} class="hl-subtle break-all">
      Catalog: {@row.default}
    </div>
    <div :if={@row.required?} class="hl-subtle">Required</div>
    """
  end

  defp origin_label(:catalog), do: "Catalog"
  defp origin_label(:operator), do: "Set here"
  defp origin_label(:platform), do: "HIAB"
  defp origin_label(:compose), do: "Compose file"

  # --- The editor -----------------------------------------------------------

  attr :editor, EnvEditor, required: true
  attr :changes, :list, required: true

  defp editor(assigns) do
    ~H"""
    <.form
      for={to_form(%{})}
      id="env-form"
      phx-change="env_change"
      phx-submit="save_env"
      autocomplete="off"
      class="flex flex-col gap-4"
    >
      <%!-- Proof that a submission actually happened: with every row removed the form has no
           `env[...]` inputs, as has a control that submitted nothing. --%>
      <input type="hidden" name="env_submitted" value="1" />
      <.table_well id="env-rows" rows={@editor.rows} row_id={fn row -> "env-row-#{row.id}" end}>
        <:col :let={row} label="Variable">
          <input
            id={"env-key-#{row.id}"}
            type="text"
            name={"env[#{row.id}][key]"}
            value={row.key}
            readonly={row.locked? or not EnvEditor.renamable?(row)}
            placeholder="VARIABLE"
            aria-label="Variable name"
            class="hl-input hl-mono"
          />
        </:col>
        <:col :let={row} label="Value">
          <.value_input row={row} />
          <input :if={row.known != nil} type="hidden" name={"env[#{row.id}][known]"} value="1" />
        </:col>
        <:col :let={row} label="From">
          <%= if row.saved do %>
            <.origin row={row.saved} />
          <% else %>
            {origin_label(:operator)}
          <% end %>
        </:col>
        <:col :let={row} label="Secret">
          <.switch
            id={"env-secret-#{row.id}"}
            checked={row.secret}
            disabled={not EnvEditor.markable?(row)}
            label={"#{variable_name(row)} is secret"}
            phx-click="toggle_env_secret"
            phx-value-id={row.id}
          />
        </:col>
        <:action :let={row}><.row_menu row={row} /></:action>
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
          <:consequence :if={EnvEditor.recreates?(@editor)}>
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
    """
  end

  attr :row, :map, required: true

  # A one-line input would drop the line ends of a value that has them.
  defp value_input(assigns) do
    assigns =
      assign(assigns,
        placeholder: placeholder(assigns.row),
        lines?: is_binary(assigns.row.value) and String.contains?(assigns.row.value, "\n")
      )

    ~H"""
    <%= if @lines? do %>
      <textarea
        id={"env-value-#{@row.id}"}
        name={"env[#{@row.id}][value]"}
        rows="4"
        readonly={@row.locked?}
        aria-label={"#{variable_name(@row)} value"}
        spellcheck="false"
        class="hl-input hl-mono h-auto py-2"
      >{Phoenix.HTML.Form.normalize_value("textarea", @row.value)}</textarea>
      <button
        :if={@row.secret and @row.revealed?}
        id={"env-hide-#{@row.id}"}
        type="button"
        phx-click="toggle_env_visibility"
        phx-value-secret={@row.id}
        class="hl-btn hl-btn-sm"
      >
        Hide {variable_name(@row)}
      </button>
    <% else %>
      <.secret_input
        id={"env-value-#{@row.id}"}
        name={"env[#{@row.id}][value]"}
        value={@row.value}
        secret={@row.secret}
        revealed={@row.revealed?}
        toggle="toggle_env_visibility"
        toggle_value={@row.id}
        field_label={variable_name(@row)}
        placeholder={@placeholder}
        readonly={@row.locked?}
        aria-label={"#{variable_name(@row)} value"}
        class="hl-input hl-mono"
      />
    <% end %>
    """
  end

  defp placeholder(%{saved: %{readable?: false}}), do: "(cannot be read)"
  defp placeholder(row), do: if(EnvEditor.unknown?(row), do: "(unchanged)", else: "value")

  attr :row, :map, required: true

  # A variable that only the catalog sets has nothing to take away.
  defp row_menu(%{row: %{saved: %{from: :catalog}, value: same, known: same}} = assigns),
    do: ~H""

  defp row_menu(%{row: %{locked?: false, saved: %{from: from, required?: true}}} = assigns)
       when from != :catalog,
       do: ~H""

  defp row_menu(assigns) do
    ~H"""
    <.overflow_menu id={"env-row-#{@row.id}-menu"} label={"Actions for #{variable_name(@row)}"}>
      <:item
        :if={@row.locked?}
        id={"env-unlock-#{@row.id}"}
        icon="hero-pencil-square"
        on_click="unlock_env_var"
        phx-value-id={@row.id}
      >
        Change {variable_name(@row)}…
      </:item>
      <:item
        :if={EnvEditor.removable?(@row) and resets?(@row)}
        id={"env-remove-#{@row.id}"}
        icon="hero-arrow-uturn-left"
        on_click="remove_env_var"
        phx-value-id={@row.id}
      >
        Reset to {@row.saved.default || @row.saved.value || "the catalog's value"}{ellipsis(@row)}
      </:item>
      <:item
        :if={EnvEditor.removable?(@row) and not resets?(@row)}
        id={"env-remove-#{@row.id}"}
        icon="hero-trash"
        danger
        on_click="remove_env_var"
        phx-value-id={@row.id}
      >
        Remove {variable_name(@row)}{ellipsis(@row)}
      </:item>
    </.overflow_menu>
    """
  end

  defp resets?(%{saved: %{in_catalog?: in_catalog?}}), do: in_catalog?
  defp resets?(_new), do: false

  # An item that opens a dialog ends in an ellipsis.
  defp ellipsis(%{locked?: true}), do: "…"
  defp ellipsis(_row), do: ""

  attr :confirm, :map, required: true

  defp confirm_dialog(assigns) do
    ~H"""
    <.dialog
      id="env-platform-dialog"
      icon="hero-exclamation-triangle"
      title={"#{@confirm.verb} #{@confirm.key}?"}
      on_cancel="cancel_env_confirm"
    >
      <p id="env-platform-warning">Set by HIAB. Changing it can break this app.</p>
      <p :if={@confirm.shared_with != []} id="env-platform-shared">
        {shared_with(@confirm.shared_with)}
      </p>
      <:actions>
        <button id="env-platform-cancel" type="button" class="hl-btn" phx-click="cancel_env_confirm">
          Keep it
        </button>
        <button
          id="env-platform-confirm"
          type="button"
          class="hl-btn hl-btn-confirm"
          phx-click="confirm_env"
        >
          {@confirm.verb}
        </button>
      </:actions>
    </.dialog>
    """
  end

  defp shared_with([name]), do: "#{name} uses the same password."

  defp shared_with(names) do
    {last, others} = List.pop_at(names, -1)
    "#{Enum.join(others, ", ")} and #{last} use the same password."
  end

  defp variable_name(row) do
    case EnvEditor.name(row) do
      "" -> "new variable"
      name -> name
    end
  end

  defp count_label(1, noun), do: "1 #{noun}"
  defp count_label(count, noun), do: "#{count} #{noun}s"
end
