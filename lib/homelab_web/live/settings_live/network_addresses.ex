defmodule HomelabWeb.SettingsLive.NetworkAddresses do
  @moduledoc """
  The Network addresses group of Settings › Infrastructure: the range that the networks of
  apps and spaces get their addresses from, a field of the settings form, and what each half
  of it is for (`Homelab.Deployments.NetworkRange`). Not for Docker Swarm, where Docker
  chooses the addresses.
  """
  use HomelabWeb, :html

  alias Homelab.Deployments.NetworkRange

  attr :range, :string, required: true, doc: "the range in use, or what was typed"
  attr :refusal, :any, required: true, doc: "`NetworkRange.refusal/0`'s result"
  attr :untrusted, :any, required: true, doc: "`NetworkRange.untrusted/0`'s result"

  def group(assigns) do
    assigns = assign(assigns, :halves, NetworkRange.halves(assigns.range))

    ~H"""
    <.settings_group
      id="infra-network-addresses"
      title="Network addresses"
      description="HIAB gives each space and each app with a domain or a TCP route a Docker network of its own, with addresses from this range. A new range is for networks made from then on. A space keeps the addresses it has. To give an app new ones, stop the app and start it again. For an app behind a VPN container, stop and start the VPN container."
    >
      <div :if={@refusal} class="px-6 py-4">
        <.notice
          id="network-range-refused"
          tone="error"
          title="No network is made and no app is moved for now."
        >
          <span class="break-words">{elem(@refusal, 1)}</span>
        </.notice>
      </div>
      <.setting_row
        id="infra-network-range"
        label="Range"
        help="A private range that nothing else on your home network or VPN has, /20 or larger. HIAB checks it against the networks and routes of this host, and cannot see what is behind your router."
      >
        <input
          type="text"
          id="network-range"
          name="network_addresses[range]"
          value={@range}
          aria-label="Range"
          class="hl-input hl-mono"
        />
      </.setting_row>
      <%= case @halves do %>
        <% {:ok, %{apps: apps, spaces: spaces}} -> %>
          <.setting_row
            id="infra-network-range-apps"
            label="For apps"
            help={"The network an app shares with the reverse proxy only. " <> trust(@untrusted, @range)}
          >
            <span class="hl-mono">{apps.range}</span>
            <:note>Room for {apps.room} apps</:note>
          </.setting_row>
          <.setting_row
            id="infra-network-range-spaces"
            label="For spaces"
            help="The network the apps and databases of a space share."
          >
            <span class="hl-mono">{spaces.range}</span>
            <:note>Room for {spaces.room} spaces</:note>
          </.setting_row>
        <% {:error, message} -> %>
          <%!-- The refusal says it of the range it is about. --%>
          <div :if={@refusal == nil or elem(@refusal, 0) != @range} class="px-6 py-4">
            <.notice id="network-range-error" tone="warning" title="This range cannot be used.">
              {message}
            </.notice>
          </div>
      <% end %>
    </.settings_group>
    """
  end

  # Another range that is typed is refused when a space's network is in this half of it.
  defp trust({range, why}, range),
    do: "Don't give this range to an app that asks which proxies to trust. " <> why

  defp trust(_trusted_or_of_another, _range),
    do: "When an app asks which proxies to trust, give it this range."
end
