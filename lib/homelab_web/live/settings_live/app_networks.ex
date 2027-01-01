defmodule HomelabWeb.SettingsLive.AppNetworks do
  @moduledoc """
  The App networks group of Settings › Infrastructure: which apps still have to move onto
  a network of their own, with what each one waits for, the one that is moving, and the ones
  whose move failed, with the reason (`Homelab.Deployments.RouteMove`).

  It renders nothing while there is nothing to move and nothing moved lately. The group
  after it is the range of addresses those networks get.
  """
  use HomelabWeb, :html

  @groups [
    failed: {"Failed", "error"},
    down: {"Down", "error"},
    crashed: {"Crashed", "error"},
    deploy_failed: {"Deploy failed", "error"},
    unhealthy: {"Unhealthy", "warning"},
    held: {"Not moved", "warning"},
    moving: {"Moving", "info"},
    deploying: {"Deploying", "info"},
    starting: {"Starting", "neutral"},
    waiting: {"Waiting", "neutral"},
    moved: {"Moved", "success"}
  ]

  attr :route_move, :any, required: true, doc: "`RouteMove.status/0`'s result"

  def group(%{route_move: {:error, reason}} = assigns) do
    assigns = assign(assigns, :reason, reason)

    ~H"""
    <.settings_group id="infra-app-networks" title="App networks">
      <div class="px-6 py-4">
        <.notice
          id="app-networks-error"
          tone="error"
          title="Could not read which networks the apps are on."
        >
          The list is back once the orchestrator answers.
          <:details>{inspect(@reason)}</:details>
        </.notice>
      </div>
    </.settings_group>
    """
  end

  def group(%{route_move: {:ok, status}} = assigns) do
    assigns = assign(assigns, status: status, rows: rows(status))

    ~H"""
    <.settings_group
      :if={@rows != []}
      id="infra-app-networks"
      title="App networks"
      description="An app with a domain or a TCP route has a network it shares with the reverse proxy only. HIAB moves the apps that are still on the network they shared with it before, one at a time, and each restarts once. An app that needs something from you first says so here."
    >
      <div :if={@status.blocked} class="px-6 py-4">
        <.notice id="app-networks-blocked" tone="warning" title="No app is moved for now.">
          <span class="break-words">{@status.blocked}</span>
        </.notice>
      </div>

      <.setting_row
        :if={@status.failed != []}
        id="app-networks-failed"
        label="Failed moves"
        help="An app whose move failed is not moved again by itself. Move again tries those that run once more. Deploying or starting an app moves it too."
      >
        <button
          type="button"
          id="app-networks-retry"
          phx-click="retry_route_moves"
          phx-disable-with="Asking…"
          class="hl-btn hl-btn-sm hl-btn-secondary"
        >
          Move again
        </button>
      </.setting_row>

      <.table_well id="app-networks" rows={@rows} row_id={&"app-network-#{&1.deployment.id}"}>
        <:col :let={row} label="App">
          <.link
            id={"app-network-#{row.deployment.id}-link"}
            navigate={~p"/deployments/#{row.deployment.id}?tab=releases"}
            class="text-primary-text"
          >
            {row.deployment.app_template.name}
          </.link>
        </:col>
        <:col :let={row} label="Space">{row.deployment.tenant.name}</:col>
        <:col :let={row} label="State">
          <.pill id={"app-network-#{row.deployment.id}-state"} tone={row.tone}>{row.state}</.pill>
        </:col>
        <:col :let={row} label="Since">
          <span class="whitespace-nowrap">
            {if row.at, do: Calendar.strftime(row.at, "%Y-%m-%d %H:%M"), else: "—"}
          </span>
        </:col>
        <:col :let={row} label="Details">
          <span id={"app-network-#{row.deployment.id}-reason"} class="break-words">
            {row.reason || "—"}
          </span>
        </:col>
      </.table_well>
    </.settings_group>
    """
  end

  attr :range, :string, required: true

  @doc """
  The range those networks get their addresses from (`Homelab.Deployments.RouteRange`), a
  field of the settings form. Not for Docker Swarm, where Docker chooses them.
  """
  def addresses(assigns) do
    ~H"""
    <.settings_group id="infra-app-addresses" title="App network addresses">
      <.setting_row
        id="infra-route-range"
        label="Range"
        help="Each app with a domain or a TCP route gets 64 addresses of this range, for the network it shares with the reverse proxy. Use a private range that nothing else on your home network or VPN has. HIAB checks it against the networks and routes of this host, and cannot see what is behind your router."
      >
        <input
          type="text"
          id="app-networks-range"
          name="app_networks[range]"
          value={@range}
          aria-label="App network addresses"
          class="hl-input hl-mono"
        />
        <:note>
          A new range is for networks made from then on. To give an app addresses in it, stop the app and start it again. For an app behind a VPN container, stop and start the VPN container.
        </:note>
      </.setting_row>
    </.settings_group>
    """
  end

  defp rows(status) do
    for {group, {state, tone}} <- @groups, entry <- Map.fetch!(status, group) do
      # When its move started or ended; the other states are not the move's.
      at = if group in [:failed, :moving, :moved], do: entry.at
      Map.merge(entry, %{state: state, tone: tone, at: at})
    end
  end
end
