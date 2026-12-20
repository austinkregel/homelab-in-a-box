defmodule HomelabWeb.CatalogLive.ObservabilityStack do
  @moduledoc """
  The observability stack in the catalog: its row in the Curated list, and the dialog that
  asks what `Homelab.Observability.StackInstall` needs before it is installed.
  """
  use HomelabWeb, :html

  alias Homelab.Observability.{StackInstall, StackRoles}

  attr :stack, :map, default: nil, doc: "the stack there is, or nil"

  def row(assigns) do
    ~H"""
    <.item_list id="catalog-stacks">
      <.list_head title="Stacks" sub="1 stack" />
      <button
        :if={is_nil(@stack)}
        id="catalog-stack-observability"
        type="button"
        class="hl-item w-full cursor-pointer text-left"
        phx-click="open_stack_install"
      >
        <.row_content sub="Metrics, logs, traces and alerts for HIAB and every app, with Grafana." />
      </button>
      <.link
        :if={@stack}
        id="catalog-stack-observability"
        navigate={~p"/settings?section=observability"}
        class="hl-item w-full text-left"
      >
        <.row_content sub={"Installed in #{@stack.tenant.name}"} />
      </.link>
    </.item_list>
    """
  end

  attr :sub, :string, required: true

  defp row_content(assigns) do
    ~H"""
    <span class="hl-item-status hl-ink-faint" aria-hidden="true">
      <.icon name="hero-chart-bar" class="hl-icon size-5" />
    </span>
    <span class="hl-item-text">
      <span class="hl-item-title block">Observability</span>
      <span class="hl-item-sub block">{@sub}</span>
    </span>
    <span class="hl-mono w-60 flex-none truncate text-ink-subtle">Docker Hub + 1 more</span>
    <span class="hl-item-meta w-[220px]">{length(StackRoles.all())} apps · 1 port</span>
    """
  end

  attr :form, :any, required: true, doc: "a form of a `Homelab.Observability.StackInstall`"
  attr :installing?, :boolean, required: true
  attr :error, :string, default: nil, doc: "why the last try did not install it"
  attr :running, :integer, required: true, doc: "how many apps are running"

  def install_dialog(assigns) do
    ~H"""
    <.dialog
      id="install-stack-dialog"
      icon="hero-chart-bar"
      title="Install the observability stack"
      sub="HIAB starts sending to it after its next restart."
      size="lg"
      on_cancel="close_stack_install"
    >
      <.form
        for={@form}
        id="install-stack-form"
        phx-change="validate_stack_install"
        phx-submit="install_stack"
        class="flex flex-col gap-4"
      >
        <.notice
          :if={@error}
          id="install-stack-error"
          tone="error"
          title="The stack was not installed"
        >
          {@error}
        </.notice>
        <div>
          <.input
            field={@form[:space]}
            id="install-stack-space"
            type="select"
            label="Space"
            options={StackInstall.space_options()}
          />
          <p class="hl-help text-xs">
            The stack's apps share this space's network, and HIAB joins it to send to them.
          </p>
        </div>
        <div>
          <.input
            field={@form[:grafana_domain]}
            id="install-stack-grafana"
            type="text"
            label="Grafana address"
            class="hl-input hl-mono"
            phx-debounce="300"
          />
          <p class="hl-help text-xs">Reachable on your LAN only.</p>
        </div>
        <div>
          <.input
            field={@form[:retention_days]}
            id="install-stack-retention"
            type="select"
            label="Keep data for"
            options={Enum.map(StackInstall.retention_days(), &{"#{&1} days", &1})}
          />
          <p class="hl-help text-xs">
            VictoriaMetrics, VictoriaLogs and VictoriaTraces delete anything older.
          </p>
        </div>
        <div class="hl-field">
          Installs
          <div id="install-stack-apps" class="flex flex-wrap gap-1.5">
            <span :for={role <- StackRoles.all()} class="hl-tag">
              {StackRoles.template(role).name}
            </span>
          </div>
          <span class="hl-help">
            cAdvisor is given Docker's socket and data folder, /sys and /proc. vlagent reads the
            log of every container on this host, including ones HIAB did not create. All of it is
            mounted read only.
          </span>
        </div>
        <.notice
          :if={@running > 0}
          id="install-stack-logs"
          tone="info"
          title="Each app's logs carry its name from its next deploy"
        >
          {running(@running)} to have its logs named sooner.
        </.notice>
      </.form>
      <:actions>
        <button
          id="install-stack-cancel"
          type="button"
          class="hl-btn"
          phx-click="close_stack_install"
          disabled={@installing?}
        >
          Cancel
        </button>
        <button
          id="install-stack-submit"
          type="submit"
          form="install-stack-form"
          class="hl-btn hl-btn-primary"
          disabled={@installing?}
        >
          {if @installing?, do: "Installing…", else: "Install stack"}
        </button>
      </:actions>
    </.dialog>
    """
  end

  defp running(1), do: "1 app is running now. Redeploy it"
  defp running(count), do: "#{count} apps are running now. Redeploy one"
end
