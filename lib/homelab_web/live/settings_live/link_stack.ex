defmodule HomelabWeb.SettingsLive.LinkStack do
  @moduledoc """
  The dialogs that make an observability stack of apps that are there already: which app
  plays each role, and, before any is replaced, what is deleted with it.

  The page keeps what `open/1` returns while they are open, and passes it through the other
  functions here.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components, only: [format_bytes: 1]
  import HomelabWeb.LocalTime

  alias Homelab.Observability.{LinkedGrafana, StackLink, StackRoles}

  @typedoc """
    * `link` - the link that `params` change
    * `params` - the answers of the form
    * `form` - the two together
    * `chosen` - the link with its answers
    * `spaces` - the spaces to choose from
    * `candidates` - the apps in the chosen one
    * `replaced` - the apps that are deleted
    * `replacing` - nil on the form, then `:reading`, and what
      `Homelab.Observability.ReplacedApps.read/1` returned
    * `linking?` - whether the stack is being linked
    * `error` - why the last try did not link it
  """
  @type state :: map()

  @doc """
  The dialog for changing `stack`, or for the first space with apps to link when there is
  no stack. Nil when there is no such space.
  """
  @spec open(Homelab.Observability.Stack.t() | nil) :: state() | nil
  def open(nil) do
    case StackLink.spaces() do
      [] -> nil
      [space | _] -> from_link(StackLink.new(space.id))
    end
  end

  def open(stack), do: from_link(StackLink.of_stack(stack))

  defp from_link(link), do: link |> StackLink.changeset(%{}) |> from_changeset()

  @doc "The dialog for a changeset of a `Homelab.Observability.StackLink`."
  @spec from_changeset(Ecto.Changeset.t()) :: state()
  def from_changeset(changeset) do
    chosen = Ecto.Changeset.apply_changes(changeset)

    %{
      link: changeset.data,
      params: changeset.params,
      form: to_form(Map.put(changeset, :action, :validate), as: :link),
      chosen: chosen,
      spaces: StackLink.spaces(),
      candidates: StackLink.candidates(String.to_integer(chosen.space)),
      replaced: StackLink.replaced(chosen),
      makes_grafana?: StackLink.makes_grafana?(chosen),
      makes_store?: StackLink.makes_store?(chosen),
      replacing: nil,
      linking?: false,
      error: nil
    }
  end

  @doc "The state with the form's answers `params`."
  @spec change(state(), map()) :: state()
  def change(%{link: link}, params), do: link |> StackLink.change(params) |> from_changeset()

  @doc "The state with `action` for the app of `role`, or for every one when it is `\"all\"`."
  @spec set_action(state(), String.t(), String.t()) :: state()
  def set_action(%{params: params} = state, role, action) do
    actions =
      for known <- StackRoles.all(),
          role in ["all", to_string(known)],
          into: %{},
          do: {to_string(StackLink.action_field(known)), action}

    change(state, Map.merge(params, actions))
  end

  @doc "Whether the stack can be linked with the answers the form has."
  @spec valid?(state()) :: boolean()
  def valid?(%{form: form}), do: form.source.valid?

  attr :state, :map, required: true
  attr :changing?, :boolean, required: true, doc: "whether there is a stack already"

  def dialogs(assigns) do
    ~H"""
    <.link_dialog :if={is_nil(@state.replacing)} state={@state} changing?={@changing?} />
    <.replace_dialog :if={@state.replacing} state={@state} />
    """
  end

  # -- which app plays each role --

  attr :state, :map, required: true
  attr :changing?, :boolean, required: true

  defp link_dialog(assigns) do
    assigns =
      assign(assigns,
        form: assigns.state.form,
        any_apps?: Enum.any?(assigns.state.candidates, fn {_role, found} -> found.apps != [] end)
      )

    ~H"""
    <.dialog
      id="link-stack-dialog"
      icon="hero-link"
      title={if @changing?, do: "Change the stack", else: "Link a stack"}
      sub="HIAB sends to it after its next restart. Your other apps keep running."
      size="xl"
      on_cancel="close_stack_link"
    >
      <.form
        for={@form}
        id="link-stack-form"
        phx-change="change_stack_link"
        phx-submit="submit_stack_link"
        class="flex flex-col gap-4"
      >
        <.notice
          :if={@state.error}
          id="link-stack-error"
          tone="error"
          title="The stack was not linked"
        >
          {@state.error}
        </.notice>
        <.input
          field={@form[:space]}
          id="link-stack-space"
          type="select"
          label="Space"
          options={Enum.map(@state.spaces, &{&1.name, to_string(&1.id)})}
        />
        <div :if={@any_apps?} class="flex items-start justify-between gap-4">
          <p class="hl-muted text-sm">
            <b>Keep</b>
            leaves an app, its settings and its data. <b>Replace</b>
            installs it again, then deletes the old app and its volumes.
          </p>
          <button
            id="link-stack-replace-all"
            type="button"
            class="hl-btn hl-btn-sm flex-none"
            phx-click="set_stack_link_action"
            phx-value-role="all"
            phx-value-action="replace"
          >
            Replace all
          </button>
        </div>
        <div id="link-stack-roles">
          <.role_row
            :for={role <- StackRoles.all()}
            role={role}
            form={@form}
            chosen={@state.chosen}
            found={@state.candidates[role]}
          />
        </div>
        <div :if={@state.makes_grafana?}>
          <.input
            field={@form[:grafana_domain]}
            id="link-stack-grafana"
            type="text"
            label="Grafana address"
            class="hl-input hl-mono"
            phx-debounce="300"
          />
          <p class="hl-help text-xs">Reachable on your LAN only.</p>
        </div>
        <div :if={@state.makes_store?}>
          <.input
            field={@form[:retention_days]}
            id="link-stack-retention"
            type="select"
            label="Keep data for"
            options={Enum.map(StackLink.retention_options(@state.link), &{"#{&1} days", &1})}
          />
          <p class="hl-help text-xs">
            The stores HIAB adds delete anything older. The ones you keep go by their own setting.
          </p>
        </div>
      </.form>
      <:actions>
        <button
          id="link-stack-cancel"
          type="button"
          class="hl-btn"
          phx-click="close_stack_link"
          disabled={@state.linking?}
        >
          Cancel
        </button>
        <button
          id="link-stack-submit"
          type="submit"
          form="link-stack-form"
          class="hl-btn hl-btn-primary"
          disabled={@state.linking? or not valid?(@state)}
        >
          {submit_label(@state, @changing?)}
        </button>
      </:actions>
    </.dialog>
    """
  end

  defp submit_label(%{linking?: true}, _changing?), do: "Linking…"
  defp submit_label(%{replaced: []}, true), do: "Change stack"
  defp submit_label(%{replaced: []}, false), do: "Link stack"
  defp submit_label(%{replaced: apps}, _changing?), do: "Link and replace #{count(apps)}…"

  attr :role, :atom, required: true
  attr :form, :any, required: true
  attr :chosen, :map, required: true
  attr :found, :map, required: true

  # Leaving one app out is what makes another's answer wrong, so an error is shown on a role
  # nobody touched too.
  defp role_row(assigns) do
    app = Map.fetch!(assigns.chosen, StackLink.app_field(assigns.role))

    assigns =
      assign(assigns,
        app: app,
        action: Map.fetch!(assigns.chosen, StackLink.action_field(assigns.role)),
        theirs?: app not in ["own", "none"],
        linked_grafana?: assigns.role == :dashboards and linked_grafana?(assigns.found.apps, app),
        template: StackRoles.template(assigns.role),
        app_field: assigns.form[StackLink.app_field(assigns.role)],
        action_field: assigns.form[StackLink.action_field(assigns.role)]
      )

    ~H"""
    <div id={"link-role-#{@role}"} class="hl-mount">
      <div class="min-w-0 flex-1 basis-52">
        <p class="font-semibold">{@template.name}</p>
        <p class="hl-help text-xs">
          {@template.description}. {if @linked_grafana? and @action == :keep,
            do: "It has HIAB's data sources beside your own.",
            else: happens(@role, @app, @action, @found.own)}
        </p>
        <p :for={error <- @app_field.errors} id={"link-role-#{@role}-error"} class="hl-err text-xs">
          {@template.name} {HomelabWeb.CoreComponents.translate_error(error)}.
        </p>
      </div>
      <input type="hidden" name={@action_field.name} value={to_string(@action)} />
      <.form_switch
        :if={@found.apps == []}
        id={"link-role-#{@role}-app"}
        name={@app_field.name}
        checked={@app == "own"}
        on="own"
        off="none"
        label={"#{@template.name} is in the stack"}
      />
      <select
        :if={@found.apps != []}
        id={"link-role-#{@role}-app"}
        name={@app_field.name}
        class="hl-input w-52"
        aria-label={"The app that is #{@template.name}"}
      >
        {Phoenix.HTML.Form.options_for_select(options(@found), @app)}
      </select>
      <div
        :if={@found.apps != []}
        class={["flex flex-none gap-2", not @theirs? && "invisible"]}
        role="group"
        aria-label={"What happens to #{@template.name}"}
      >
        <button
          :for={{value, label} <- [keep: "Keep", replace: "Replace"]}
          id={"link-role-#{@role}-#{value}"}
          type="button"
          phx-click="set_stack_link_action"
          phx-value-role={@role}
          phx-value-action={value}
          disabled={not @theirs?}
          aria-pressed={to_string(@action == value)}
          class={["hl-btn hl-btn-sm hl-btn-secondary", @action == value && "hl-primary"]}
        >
          {label}
        </button>
      </div>
    </div>
    """
  end

  # Whether the chosen Grafana was given what it needs by an earlier link.
  defp linked_grafana?(apps, id) do
    Enum.any?(apps, &(to_string(&1.id) == id and LinkedGrafana.changes(&1) == {:ok, %{}}))
  end

  # The slug tells apps of the same name apart.
  defp options(%{own: own, apps: apps}) do
    names = Enum.frequencies_by(apps, & &1.app_template.name)

    theirs =
      for %{id: id, app_template: %{name: name, slug: slug}} <- apps,
          do: {if(names[name] > 1, do: slug, else: name), to_string(id)}

    hiab = if own, do: "The one HIAB made", else: "Add a new one"
    theirs ++ [{hiab, "own"}, {"None", "none"}]
  end

  defp happens(_role, "none", _action, _own), do: "Left out of the stack."
  defp happens(_role, "own", _action, nil), do: "HIAB adds one."
  defp happens(_role, "own", _action, _own), do: "HIAB uses the one it made."

  defp happens(_role, _app, :replace, _own),
    do: "Installed again, then this one and its volumes are deleted."

  defp happens(:metrics, _app, :keep, _own), do: "HIAB's metrics go to this one."
  defp happens(:logs, _app, :keep, _own), do: "HIAB's logs go to this one."
  defp happens(:traces, _app, :keep, _own), do: "HIAB's traces go to this one."
  defp happens(:alerts, _app, :keep, _own), do: "HIAB's alerts go to this one."

  defp happens(:dashboards, _app, :keep, _own),
    do: "It restarts to load HIAB's data sources. Your own stay."

  defp happens(_role, _app, :keep, _own), do: "HIAB adds its own beside this one."

  # -- what is deleted --

  attr :state, :map, required: true

  defp replace_dialog(assigns) do
    %{spaces: spaces, chosen: chosen, replaced: replaced} = assigns.state

    assigns =
      assign(assigns,
        apps: count(replaced),
        their: if(length(replaced) == 1, do: "its", else: "their"),
        space: Enum.find(spaces, &(to_string(&1.id) == chosen.space)).name,
        address: if(assigns.state.makes_grafana?, do: chosen.grafana_domain)
      )

    ~H"""
    <.dialog
      id="replace-apps-dialog"
      icon="hero-arrow-path"
      title={"Replace #{@apps} in #{@space}?"}
      sub="Nothing is deleted until the new apps are running."
      size="lg"
      on_cancel="keep_stack_apps"
    >
      <div class="flex flex-col gap-4">
        <%= case @state.replacing do %>
          <% :reading -> %>
            <p id="replace-apps-reading" class="hl-row hl-muted" role="status">
              <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-4" /></span>
              Reading what is in {@their} volumes…
            </p>
          <% {:error, reason} -> %>
            <.notice
              id="replace-apps-error"
              tone="error"
              title="What would be deleted could not be read"
            >
              {reason}
            </.notice>
          <% {:ok, losses} -> %>
            <p id="replace-apps-lost" class="hl-muted">
              The new {if length(losses) == 1, do: "app starts", else: "apps start"} with empty
              volumes. Then the old {if length(losses) == 1, do: "one is", else: "ones are"} deleted
              with the volumes listed here. {lost(losses)}
            </p>
            <div id="replace-apps-list">
              <div :for={app <- losses} id={"replace-app-#{app.id}"} class="hl-mount">
                <div class="flex min-w-0 flex-1 flex-col gap-1">
                  <p class="font-semibold">{app.name}</p>
                  <p :if={app.volumes == []} class="hl-help text-xs">No volumes of its own</p>
                  <.volume :for={volume <- app.volumes} volume={volume} />
                  <p :if={app.stays != []} class="hl-help text-xs">
                    Not deleted: <span class="hl-mono break-all">{Enum.join(app.stays, ", ")}</span>
                  </p>
                  <p :if={gone(app, @address) != []} class="hl-help text-xs">
                    No longer opens at
                    <span class="hl-mono break-all">{Enum.join(gone(app, @address), ", ")}</span>
                  </p>
                </div>
              </div>
            </div>
            <p :if={backed_up?(losses)} id="replace-apps-backups" class="hl-muted">
              HIAB can't restore the backups of a deleted app. The backup files stay where they are.
            </p>
        <% end %>
      </div>
      <:actions>
        <button
          id="replace-apps-cancel"
          type="button"
          class="hl-btn"
          phx-click="keep_stack_apps"
          disabled={@state.linking?}
        >
          Go back
        </button>
        <button
          id="replace-apps-confirm"
          type="button"
          class="hl-btn hl-btn-confirm"
          phx-click="replace_stack_apps"
          disabled={@state.linking? or not match?({:ok, _}, @state.replacing)}
        >
          {if @state.linking?,
            do: "Linking…",
            else: "Replace #{@apps} and delete #{@their} data"}
        </button>
      </:actions>
    </.dialog>
    """
  end

  attr :volume, :map, required: true

  defp volume(assigns) do
    ~H"""
    <p id={"replace-volume-#{@volume.name}"} class="flex flex-wrap gap-x-3 text-xs">
      <span class="hl-mono break-all">{@volume.name}</span>
      <span class="hl-subtle">{size(@volume.size)}</span>
      <span :if={@volume.folder} class="hl-subtle">
        Its files stay in <span class="hl-mono break-all">{@volume.folder}</span>
      </span>
      <span :if={is_nil(@volume.folder) and is_nil(@volume.backed_up_at)} class="hl-ink-warning">
        No backup
      </span>
      <span :if={@volume.backed_up_at} class="hl-subtle">
        Backed up
        <.local_time
          id={"replace-volume-#{@volume.name}-backup"}
          at={@volume.backed_up_at}
          format="short"
        />
      </span>
    </p>
    """
  end

  defp size(nil), do: "Size unknown"
  defp size(bytes), do: format_bytes(bytes)

  defp lost(replaced) do
    lost =
      for %{volumes: volumes} <- replaced,
          %{folder: nil, backed_up_at: nil, size: size} <- volumes,
          do: size

    cond do
      lost == [] -> ""
      nil in lost -> "What is in a volume without a backup can't be recovered."
      true -> "#{format_bytes(Enum.sum(lost))} has no backup and can't be recovered."
    end
  end

  defp backed_up?(replaced),
    do: Enum.any?(replaced, fn app -> Enum.any?(app.volumes, & &1.backed_up_at) end)

  defp gone(app, address), do: app.addresses -- [address]

  defp count([_app]), do: "1 app"
  defp count(apps), do: "#{length(apps)} apps"
end
