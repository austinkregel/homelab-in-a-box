defmodule HomelabWeb.CatalogLive.StalwartStack do
  @moduledoc """
  Stalwart in the catalog: its row in the Curated list, and the dialog that asks what
  `Homelab.Stalwart.Install` needs before it is installed.
  """
  use HomelabWeb, :html

  import HomelabWeb.CatalogLive.StackFields

  alias Homelab.Stalwart.{Install, Records, Roles}

  attr :server, :map, default: nil, doc: "the mail server there is, or nil"

  def row(assigns) do
    ~H"""
    <button
      :if={is_nil(@server)}
      id="catalog-stack-stalwart"
      type="button"
      class="hl-item w-full cursor-pointer text-left"
      phx-click="open_stack_install"
      phx-value-stack="stalwart"
    >
      <.row_content sub="Mail, calendars and contacts that stay inside your network." />
    </button>
    <.link
      :if={@server}
      id="catalog-stack-stalwart"
      navigate={~p"/settings?section=mail"}
      class="hl-item w-full text-left"
    >
      <.row_content sub={"Installed in #{@server.deployment.tenant.name}"} />
    </.link>
    """
  end

  attr :sub, :string, required: true

  defp row_content(assigns) do
    ~H"""
    <span class="hl-item-status hl-ink-faint" aria-hidden="true">
      <.icon name="hero-envelope" class="hl-icon size-5" />
    </span>
    <span class="hl-item-text">
      <span class="hl-item-title block">Stalwart</span>
      <span class="hl-item-sub block">{@sub}</span>
    </span>
    <span class="hl-mono w-60 flex-none truncate text-ink-subtle">GitHub (GHCR) / stalwart</span>
    <span class="hl-item-meta w-[220px]">1 app · {length(Roles.mail_ports())} ports</span>
    """
  end

  attr :form, :any, required: true, doc: "a form of a `Homelab.Stalwart.Install`"
  attr :installing?, :boolean, required: true
  attr :error, :string, default: nil, doc: "why the last try did not install it"

  def install_dialog(assigns) do
    ~H"""
    <.dialog
      id="install-stalwart-dialog"
      icon="hero-envelope"
      title="Install Stalwart"
      sub="Mail, calendars and contacts for your own network."
      size="lg"
      on_cancel="close_stack_install"
    >
      <.form
        for={@form}
        id="install-stalwart-form"
        phx-change="validate_stack_install"
        phx-submit="install_stack"
        class="flex flex-col gap-4"
        autocomplete="off"
      >
        <.notice
          :if={@error}
          id="install-stalwart-error"
          tone="error"
          title="Stalwart was not installed"
        >
          {@error}
        </.notice>
        <.input
          field={@form[:space]}
          id="install-stalwart-space"
          type="select"
          label="Space"
          options={Install.space_options()}
        />
        <div>
          <.input
            field={@form[:mail_domain]}
            id="install-stalwart-mail-domain"
            type="select"
            label="Mail domain"
            class="hl-input hl-mono"
            options={Install.mail_domains()}
          />
          <p class="hl-help text-xs">
            On your network, all mail to this domain is delivered here, even if it has a mail
            provider elsewhere. Its public records are not changed.
          </p>
        </div>
        <div>
          <.input field={@form[:suggested]} id="install-stalwart-suggested" type="hidden" />
          <.input
            field={@form[:domain]}
            id="install-stalwart-domain"
            type="text"
            label="Address"
            class="hl-input hl-mono"
            phx-debounce="300"
          />
          <p class="hl-help text-xs">
            For mail, calendar and contact apps, and Stalwart's web admin. Reachable on your LAN
            only.
          </p>
        </div>
        <div>
          <label for="install-stalwart-inbox" class="hl-field">Catch-all inbox</label>
          <div class="mt-1.5 flex items-baseline gap-2">
            <div class="min-w-0 flex-1">
              <.input
                field={@form[:inbox]}
                id="install-stalwart-inbox"
                type="text"
                class="hl-input hl-mono"
                phx-debounce="300"
              />
            </div>
            <span id="install-stalwart-inbox-domain" class="hl-mono text-ink-subtle">
              @{@form[:mail_domain].value}
            </span>
          </div>
          <p class="hl-help text-xs">
            Gets mail to any address that has no account of its own. HIAB makes its password, and
            shows it in Settings › Mail.
          </p>
        </div>
        <div class="hl-field">
          Ports on this host
          <div id="install-stalwart-ports" class="flex flex-wrap gap-1.5">
            <span :for={{port, _listener, label} <- Roles.mail_ports()} class="hl-tag">
              {port} {label}
            </span>
          </div>
        </div>
        <div class="hl-field">
          Also sets up
          <div id="install-stalwart-also" class="flex flex-wrap gap-1.5">
            <span class="hl-tag">{records()}</span>
            <span class="hl-tag">Certificate for {@form[:domain].value}</span>
            <span class="hl-tag">Daily backup</span>
          </div>
        </div>
        <.notice id="install-stalwart-inside" tone="info" title="No mail leaves your network">
          Stalwart refuses recipients at any other domain. Its spam filter is off, because it
          looks senders up on the internet.
        </.notice>
      </.form>
      <:actions>
        <.install_actions
          id="install-stalwart"
          installing?={@installing?}
          label="Install Stalwart"
        />
      </:actions>
    </.dialog>
    """
  end

  defp records do
    case Records.provider() do
      nil -> "1 MX and 5 SRV records"
      provider -> "1 MX and 5 SRV records in #{provider}"
    end
  end
end
