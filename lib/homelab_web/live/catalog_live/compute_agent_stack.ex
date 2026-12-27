defmodule HomelabWeb.CatalogLive.ComputeAgentStack do
  @moduledoc """
  compute-agent-server in the catalog: its row in the Curated list, and the dialog that asks
  what `Homelab.ComputeAgent.Install` needs before it is installed.
  """
  use HomelabWeb, :html

  import HomelabWeb.CatalogLive.StackFields

  alias Homelab.ComputeAgent.Install

  attr :spaces, :list, required: true, doc: "the spaces that have compute-agent-server"

  def row(assigns) do
    ~H"""
    <button
      id="catalog-stack-compute-agent"
      type="button"
      class="hl-item w-full cursor-pointer text-left"
      phx-click="open_stack_install"
      phx-value-stack="compute-agent"
    >
      <span class="hl-item-status hl-ink-faint" aria-hidden="true">
        <.icon name="hero-computer-desktop" class="hl-icon size-5" />
      </span>
      <span class="hl-item-text">
        <span class="hl-item-title block">compute-agent-server</span>
        <span class="hl-item-sub block">{sub(@spaces)}</span>
      </span>
      <span class="hl-mono w-60 flex-none truncate text-ink-subtle">GHCR</span>
      <span class="hl-item-meta w-[220px]">1 app · 1 port</span>
    </button>
    """
  end

  defp sub([]), do: "Watch and control the machines that run compute-agent."
  defp sub(spaces), do: "Installed in #{Enum.map_join(spaces, ", ", & &1.name)}"

  attr :form, :any, required: true, doc: "a form of a `Homelab.ComputeAgent.Install`"
  attr :installing?, :boolean, required: true
  attr :error, :string, default: nil, doc: "why the last try did not install it"

  def install_dialog(assigns) do
    ~H"""
    <.dialog
      id="install-compute-agent-dialog"
      icon="hero-computer-desktop"
      title="Install compute-agent-server"
      sub="It signs people in through your identity provider."
      size="xl"
      on_cancel="close_stack_install"
    >
      <.form
        for={@form}
        id="install-compute-agent-form"
        phx-change="validate_stack_install"
        phx-submit="install_stack"
        class="flex flex-col gap-4"
        autocomplete="off"
      >
        <.notice
          :if={@error}
          id="install-compute-agent-error"
          tone="error"
          title="compute-agent-server was not installed"
        >
          {@error}
        </.notice>
        <.address_fields id="install-compute-agent" form={@form} spaces={Install.space_options()}>
          Reachable by anyone who can reach Traefik. The machines connect here too.
        </.address_fields>
        <.client_fields
          id="install-compute-agent"
          form={@form}
          addresses={Install.redirect_addresses(@form[:domain].value)}
        />
        <div>
          <.input
            field={@form[:admin_permission]}
            id="install-compute-agent-admin-permission"
            type="text"
            label="Administrator permission"
            class="hl-input hl-mono"
            phx-debounce="300"
          />
          <p class="hl-help text-xs">
            Everyone who has this permission at the client can open a shell on every machine.
          </p>
        </div>
        <div>
          <.input
            field={@form[:agent_token]}
            id="install-compute-agent-agent-token"
            type="password"
            label="Agent token (optional)"
            class="hl-input hl-mono"
            autocomplete="new-password"
            phx-debounce="300"
          />
          <p class="hl-help text-xs">
            Enter the token your machines already have, or leave it empty for a new one.
          </p>
        </div>
      </.form>
      <:actions>
        <.install_actions
          id="install-compute-agent"
          installing?={@installing?}
          label="Install compute-agent-server"
        />
      </:actions>
    </.dialog>
    """
  end
end
