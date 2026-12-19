defmodule HomelabWeb.Layouts do
  @moduledoc """
  Application layouts and sidebar navigation.
  """
  use HomelabWeb, :html

  alias Homelab.Accounts
  alias Homelab.SystemStatus

  embed_templates "layouts/*"

  defp notif_dot("error"), do: "bg-[var(--error)]"
  defp notif_dot("warning"), do: "bg-[var(--warning)]"
  defp notif_dot("success"), do: "bg-[var(--success)]"
  defp notif_dot(_info), do: "bg-[var(--info)]"

  @doc """
  The app shell: the sidebar, then the page in one centred column.

  The sidebar's top holds the mark, the main destinations and the spaces; its foot holds
  Activity, Settings, the signed-in user with sign-out and notifications, the system status and
  the theme switch.

  A page about one object renders its `<.context_bar>` in `context`, above the column; a
  settings page renders its `<.savebar>` in `footer`, under it.
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"

  attr :page_title, :string, default: nil, doc: "the current page title for nav highlighting"
  attr :tenants, :list, default: [], doc: "list of tenants to show in the sidebar"
  attr :current_user, :map, default: nil, doc: "the currently logged-in user"
  attr :notification_count, :integer, default: 0, doc: "unread notification count"
  attr :notifications, :list, default: [], doc: "recent notifications for the dropdown"

  attr :system_status, :any,
    required: true,
    doc: "Homelab.SystemStatus.current/0, as the :system_status on_mount hook assigns it"

  slot :context, doc: "the page's context bar, above the column"
  slot :inner_block, required: true
  slot :footer, doc: "the page's save bar, under the column"

  def app(assigns) do
    # The destinations behind the router's admin pipeline are offered only to an
    # administrator, by the predicate RequireAdmin uses; a member would only be refused.
    assigns = assign(assigns, :admin?, Accounts.admin?(assigns.current_user))

    ~H"""
    <div class="hl-frame h-screen overflow-hidden">
      <%!-- Only the top scrolls. The notification panel in the foot is wider than the sidebar,
      and any overflow but visible on one of its ancestors here would clip it. --%>
      <aside id="app-sidebar" class="hl-rail flex flex-col gap-0.5 p-3">
        <div id="sidebar-top" class="flex min-h-0 flex-1 flex-col gap-0.5 overflow-y-auto">
          <a href="/" class="hl-row flex-nowrap gap-3 px-1 pt-1 pb-3">
            <.logo_mark size={32} />
            <div>
              <b>Homelab</b>
              <div class="hl-subtle">Homelab-in-a-box</div>
            </div>
          </a>

          <nav id="sidebar-nav" aria-label="Main" class="flex flex-col gap-0.5">
            <div class="hl-caps px-3 pb-1">Main</div>
            <.sidebar_link
              path={~p"/"}
              icon="hero-squares-2x2"
              label="Dashboard"
              active={@page_title == "Dashboard"}
            />
            <.sidebar_link
              :if={@admin?}
              path={~p"/apps"}
              icon="hero-squares-plus"
              label="Apps"
              active={@page_title == "Apps"}
            />
            <.sidebar_link
              :if={@admin?}
              path={~p"/catalog"}
              icon="hero-rectangle-stack"
              label="Catalog"
              active={@page_title == "Catalog"}
            />
            <.sidebar_link
              :if={@admin?}
              path={~p"/workbench"}
              icon="hero-wrench-screwdriver"
              label="Workbench"
              active={@page_title == "Workbench"}
            />
            <.sidebar_link
              :if={@admin?}
              path={~p"/deploy/new"}
              icon="hero-rocket-launch"
              label="New Deployment"
              active={@page_title == "New Deployment"}
            />
            <.sidebar_link
              :if={@admin?}
              path={~p"/containers"}
              icon="hero-cube"
              label="Containers"
              active={@page_title == "Containers"}
            />
            <.sidebar_link
              :if={@admin?}
              path={~p"/storage"}
              icon="hero-circle-stack"
              label="Storage"
              active={@page_title == "Storage"}
            />
            <.sidebar_link
              path={~p"/domains"}
              icon="hero-globe-alt"
              label="Domains"
              active={@page_title == "Domains & DNS"}
            />
            <.sidebar_link
              path={~p"/backups"}
              icon="hero-archive-box"
              label="Backups"
              active={@page_title == "Backups"}
            />
            <.sidebar_link
              path={~p"/telemetry"}
              icon="hero-chart-bar"
              label="Telemetry"
              active={@page_title == "Telemetry"}
            />

            <.link
              :if={@admin?}
              id="sidebar-spaces"
              navigate={~p"/spaces"}
              class="hl-caps px-3 pt-4 pb-1 hover:text-[color:var(--ink)] transition-colors"
            >
              Spaces
            </.link>
            <div :if={!@admin?} id="sidebar-spaces" class="hl-caps px-3 pt-4 pb-1">Spaces</div>
            <p :if={@tenants == []} class="hl-subtle px-3 py-2">No spaces yet</p>
            <.sidebar_link
              :for={tenant <- @tenants}
              id={"sidebar-space-#{tenant.id}"}
              path={@admin? && ~p"/spaces/#{tenant.id}"}
              icon="hero-folder-solid"
              label={tenant.name}
              active={@page_title == tenant.name}
            />
          </nav>
        </div>

        <div
          id="sidebar-bottom"
          class="flex flex-none flex-col gap-0.5 border-t border-[color:var(--line)] pt-2"
        >
          <.sidebar_link
            path={~p"/activity"}
            icon="hero-clock"
            label="Activity"
            active={@page_title == "Activity"}
          />
          <.sidebar_link
            :if={@admin?}
            path={~p"/settings"}
            icon="hero-cog-6-tooth"
            label="Settings"
            active={@page_title == "Settings"}
          />
          <div :if={@current_user} id="sidebar-user" class="hl-row flex-nowrap gap-3 px-3 py-2">
            <span class="flex size-8 flex-none items-center justify-center rounded-full bg-[var(--primary-soft)] text-xs font-bold text-[color:var(--primary-text)]">
              {String.first(@current_user.name || @current_user.email || "?")}
            </span>
            <div class="min-w-0 flex-1">
              <div class="truncate text-xs font-medium">
                {@current_user.name || @current_user.email}
              </div>
              <.link
                id="sidebar-sign-out"
                href={~p"/auth/logout"}
                class="hl-subtle text-[11px] hover:text-[color:var(--ink)] transition-colors"
              >
                Sign out
              </.link>
            </div>
            <div class="relative" phx-click-away={JS.hide(to: "#notif-dropdown")}>
              <button
                id="notif-button"
                type="button"
                phx-click={JS.toggle(to: "#notif-dropdown")}
                class="hl-btn hl-btn-icon relative"
                aria-label={
                  if @notification_count > 0,
                    do: "Notifications, #{@notification_count} unread",
                    else: "Notifications"
                }
              >
                <.icon name="hero-bell" class="hl-icon size-5" />
                <span
                  :if={@notification_count > 0}
                  id="notif-count"
                  class="absolute top-0.5 right-0.5 h-4 min-w-4 rounded-full bg-[var(--error)] text-center text-[10px] font-bold leading-4 text-[color:var(--base-100)]"
                >
                  {min(@notification_count, 9)}
                </span>
              </button>
              <div
                id="notif-dropdown"
                phx-window-keydown={JS.hide(to: "#notif-dropdown")}
                phx-key="escape"
                class="hidden absolute bottom-full left-0 z-50 mb-2 max-h-96 w-80 overflow-y-auto rounded-[var(--radius-lg)] border border-[color:var(--line-strong)] bg-[var(--base-100)] shadow-[var(--shadow-overlay)]"
              >
                <div class="flex items-center justify-between border-b border-[color:var(--line)] px-4 py-2.5">
                  <span class="text-sm font-semibold">Notifications</span>
                  <button
                    :if={@notifications != []}
                    type="button"
                    phx-click="notif-mark-all-read"
                    class="cursor-pointer text-xs text-[color:var(--primary-text)] hover:underline"
                  >
                    Mark all read
                  </button>
                </div>
                <div :if={@notifications == []} class="hl-subtle px-4 py-6 text-center">
                  No notifications yet.
                </div>
                <button
                  :for={n <- @notifications}
                  type="button"
                  phx-click="notif-open"
                  phx-value-id={n.id}
                  class={[
                    "w-full cursor-pointer border-b border-[color:var(--line)] px-4 py-3 text-left hover:bg-[var(--wash)]",
                    is_nil(n.read_at) && "bg-[var(--primary-soft)]"
                  ]}
                >
                  <div class="flex items-start gap-2">
                    <span class={["hl-dot mt-1.5", notif_dot(n.severity)]}></span>
                    <div class="min-w-0">
                      <p class="truncate text-xs font-semibold">{n.title}</p>
                      <p :if={n.body} class="hl-muted line-clamp-2 text-[11px]">{n.body}</p>
                    </div>
                  </div>
                </button>
                <.link
                  navigate={~p"/activity"}
                  class="block px-4 py-2.5 text-center text-xs text-[color:var(--primary-text)] hover:bg-[var(--wash)]"
                >
                  View all activity
                </.link>
              </div>
            </div>
          </div>
          <.system_status status={@system_status} />
          <.theme_toggle />
        </div>
      </aside>

      <main id="app-main" class="hl-main overflow-y-auto">
        {render_slot(@context)}
        <div class="hl-column">
          {render_slot(@inner_block)}
        </div>
        {render_slot(@footer)}
      </main>
    </div>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  The first-run setup screen: no sidebar, the mark and product name with "Initial setup",
  the compact stepper at `current` of `steps`, the step's title, its cards, then its actions.
  """
  attr :flash, :map, required: true
  attr :page_title, :string, default: nil
  attr :steps, :list, required: true, doc: "each step's label, in order"
  attr :current, :integer, required: true, doc: "the current step, counted from 1"

  slot :title, required: true, doc: "the step's h1"
  slot :inner_block, required: true, doc: "the step's cards"
  slot :actions, required: true, doc: "Back, then the forward button"

  def setup(assigns) do
    ~H"""
    <main id="setup-main">
      <.auth_page id="setup" variant="flow" context="Initial setup">
        <:stepper>
          <.stepper id="setup-steps" label="Setup steps" steps={@steps} current={@current} compact />
        </:stepper>
        <:title>{render_slot(@title)}</:title>
        {render_slot(@inner_block)}
        <:actions>{render_slot(@actions)}</:actions>
      </.auth_page>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  attr :status, :any, required: true

  # "System ready" only when every check in `Homelab.SystemStatus` passed; otherwise a line
  # for each one that failed.
  defp system_status(assigns) do
    {state, tone, lines} =
      case assigns.status do
        :monitor_not_running ->
          {"unknown", "bg-[var(--warning)]", ["Status monitor not running"]}

        :checking ->
          {"checking", "bg-[var(--ink-faint)]", ["Checking system status"]}

        %SystemStatus{} = status ->
          case SystemStatus.problems(status) do
            [] -> {"ready", "bg-[var(--success)]", ["System ready"]}
            problems -> {"not-ready", "bg-[var(--error)]", problems}
          end
      end

    assigns = assign(assigns, state: state, tone: tone, lines: lines)

    ~H"""
    <div id="sidebar-status" data-state={@state} class="flex flex-col gap-0.5 px-3 py-1">
      <div :for={line <- @lines} class="hl-row flex-nowrap">
        <span class={["hl-dot", @tone]}></span>
        <span class="hl-subtle">{line}</span>
      </div>
    </div>
    """
  end

  attr :id, :string, default: nil
  attr :path, :any, required: true, doc: "the path the link opens, or false"
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :active, :boolean, default: false

  # A plain row when `path` is false, for a viewer who may not open what it names.
  defp sidebar_link(%{path: false} = assigns) do
    ~H"""
    <div
      id={@id}
      class="flex w-full items-center gap-[var(--space-3)] px-[var(--space-3)] py-[var(--space-2)] text-sm font-medium text-[color:var(--ink-muted)]"
    >
      <.icon name={@icon} class="hl-icon size-5" />
      <span class="truncate">{@label}</span>
    </div>
    """
  end

  defp sidebar_link(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={@path}
      class="hl-nav transition-colors"
      aria-current={@active && "page"}
    >
      <.icon name={@icon} class="hl-icon size-5" />
      <span class="truncate">{@label}</span>
    </.link>
    """
  end

  @doc """
  Shows the flash group with standard titles and content: the flashes stacked in the top-right
  corner, one under the other, so an info and an error shown together are both readable.
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div
      id={@id}
      aria-live="polite"
      class="fixed top-4 right-4 z-50 flex max-w-[calc(100vw-2rem)] flex-col items-end gap-2"
    >
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={show(".phx-client-error #client-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={show(".phx-server-error #server-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  The theme switch: match the system, light or dark.

  The choice lives in the browser (`localStorage` and the `data-theme` attribute, set by the
  script in the root layout), so the selected button is marked by CSS on that attribute rather
  than by server state.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div
      id="theme-switch"
      role="group"
      aria-label="Theme"
      class="mt-1 flex rounded-full bg-[var(--wash)] p-0.5"
    >
      <button
        id="theme-system"
        type="button"
        aria-label="Match the system"
        class={[
          theme_button_class(),
          "[:root:not([data-theme])_&]:bg-[var(--base-100)] [:root:not([data-theme])_&]:text-[color:var(--ink)]"
        ]}
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop" class="hl-icon size-3.5" />
      </button>
      <button
        id="theme-light"
        type="button"
        aria-label="Light"
        class={[
          theme_button_class(),
          "[[data-theme=light]_&]:bg-[var(--base-100)] [[data-theme=light]_&]:text-[color:var(--ink)]"
        ]}
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun" class="hl-icon size-3.5" />
      </button>
      <button
        id="theme-dark"
        type="button"
        aria-label="Dark"
        class={[
          theme_button_class(),
          "[[data-theme=dark]_&]:bg-[var(--base-100)] [[data-theme=dark]_&]:text-[color:var(--ink)]"
        ]}
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon" class="hl-icon size-3.5" />
      </button>
    </div>
    """
  end

  defp theme_button_class do
    "flex h-7 flex-1 cursor-pointer items-center justify-center rounded-full " <>
      "text-[color:var(--ink-subtle)] transition-colors hover:text-[color:var(--ink)]"
  end
end
