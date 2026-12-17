defmodule HomelabWeb.SettingsLive.DnsSection do
  @moduledoc """
  The DNS & Domains section of Settings: the registrar, the public and internal DNS
  providers with their credentials, the ACME email and DNS-01 credential TLS issuance
  uses, and the host address every record points at.
  """
  use HomelabWeb, :html

  # The stored credentials the Danger group below has a Clear button for, by the key each
  # button posts. `clear_setting` deletes these and refuses every other key.
  @clearable_settings ~w(cloudflare_api_token acme_dns_api_token)

  @doc "The setting keys this section offers to clear."
  def clearable_settings, do: @clearable_settings

  attr :registrar_options, :list, required: true
  attr :dns_provider_options, :list, required: true
  attr :selected_registrar, :string, required: true
  attr :selected_public_dns, :string, required: true
  attr :selected_internal_dns, :string, required: true
  attr :cloudflare_token_set?, :boolean, required: true
  attr :acme_token_set?, :boolean, required: true
  attr :acme_token_source, :atom, required: true
  attr :acme_email, :string, required: true
  attr :acme_email_saved?, :boolean, required: true
  attr :acme_email_error, :string, default: nil
  attr :namecheap_api_user, :string, required: true
  attr :namecheap_api_key_set?, :boolean, required: true
  attr :namecheap_client_ip, :string, required: true
  attr :namecheap_use_sandbox, :string, required: true
  attr :unifi_host, :string, required: true
  attr :unifi_api_key_set?, :boolean, required: true
  attr :unifi_site, :string, required: true
  attr :unifi_api_version, :string, required: true
  attr :unifi_skip_tls_verify, :string, required: true
  attr :host_addresses, :list, required: true
  attr :dns_publish_address, :string, required: true
  attr :detected_publish_address, :string, required: true
  attr :pihole_url, :string, required: true
  attr :pihole_api_key_set?, :boolean, required: true

  def section(assigns) do
    ~H"""
    <div id="dns-section" class="hl-settings">
      <%!-- The `:if`-gated credential rows below (Cloudflare token, the Namecheap fields)
            follow the selects as they change, before anything is saved. --%>
      <.form
        for={%{}}
        id="settings-form"
        phx-change="settings_change"
        phx-submit="save_settings"
        class="hl-settings"
      >
        <.settings_group id="dns-registrar" title="Domain registrar">
          <.setting_row
            id="setting-dns-registrar"
            label="Registrar provider"
            help="Syncs your domain list and creates DNS zones from it."
          >
            <select
              id="dns-registrar-select"
              name="dns[registrar]"
              aria-label="Registrar provider"
              class="hl-input"
            >
              <option value="">None</option>
              <option
                :for={mod <- @registrar_options}
                value={mod.driver_id()}
                selected={@selected_registrar == mod.driver_id()}
              >
                {mod.display_name()}
              </option>
            </select>
          </.setting_row>

          <.setting_row
            :if={@selected_registrar == "cloudflare"}
            id="setting-dns-cloudflare-token-registrar"
            label="Cloudflare API token"
            help="Used for registrar sync and public DNS records."
          >
            <input
              id="dns-cloudflare-api-token-registrar"
              type="password"
              name="dns[cloudflare_api_token]"
              phx-update="ignore"
              placeholder={if(@cloudflare_token_set?, do: "••••••••", else: "Enter API token")}
              aria-label="Cloudflare API token"
              class="hl-input"
            />
          </.setting_row>

          <%= if @selected_registrar == "namecheap" do %>
            <.setting_row id="setting-dns-namecheap-user" label="API username">
              <input
                type="text"
                id="dns-namecheap-api-user"
                name="dns[namecheap_api_user]"
                value={@namecheap_api_user}
                placeholder="Your Namecheap username"
                aria-label="API username"
                class="hl-input"
              />
            </.setting_row>
            <.setting_row id="setting-dns-namecheap-key" label="API key">
              <input
                id="dns-namecheap-api-key"
                type="password"
                name="dns[namecheap_api_key]"
                phx-update="ignore"
                placeholder={
                  if(@namecheap_api_key_set?, do: "••••••••", else: "Enter Namecheap API key")
                }
                aria-label="Namecheap API key"
                class="hl-input"
              />
            </.setting_row>
            <.setting_row
              id="setting-dns-namecheap-client-ip"
              label="Whitelisted client IP"
              help="The IP address whitelisted in your Namecheap API settings."
            >
              <input
                type="text"
                id="dns-namecheap-client-ip"
                name="dns[namecheap_client_ip]"
                value={@namecheap_client_ip}
                placeholder="e.g. 203.0.113.5"
                aria-label="Whitelisted client IP"
                class="hl-input hl-mono"
              />
            </.setting_row>
            <.setting_row
              id="setting-dns-namecheap-sandbox"
              label="Use sandbox API"
              help="Sends registrar requests to Namecheap's sandbox, for testing."
            >
              <.form_switch
                id="dns-namecheap-use-sandbox"
                name="dns[namecheap_use_sandbox]"
                checked={@namecheap_use_sandbox == "true"}
                label="Use sandbox API"
              />
            </.setting_row>
          <% end %>
        </.settings_group>

        <.settings_group id="dns-public" title="Public DNS">
          <.setting_row
            id="setting-dns-public-provider"
            label="Provider"
            help={public_provider_help(@selected_public_dns, @selected_registrar)}
          >
            <select
              id="dns-public-provider-select"
              name="dns[public_dns_provider]"
              aria-label="Public DNS provider"
              class="hl-input"
            >
              <option value="">None</option>
              <option
                :for={mod <- Enum.filter(@dns_provider_options, &(&1.scope() == :public))}
                value={mod.driver_id()}
                selected={@selected_public_dns == mod.driver_id()}
              >
                {mod.display_name()}
              </option>
            </select>
          </.setting_row>
          <.setting_row
            :if={@selected_public_dns == "cloudflare" and @selected_registrar != "cloudflare"}
            id="setting-dns-cloudflare-token-public"
            label="Cloudflare API token"
            help="Required to create and manage DNS records through the Cloudflare API."
          >
            <input
              id="dns-cloudflare-api-token-public"
              type="password"
              name="dns[cloudflare_api_token]"
              phx-update="ignore"
              placeholder={if(@cloudflare_token_set?, do: "••••••••", else: "Enter API token")}
              aria-label="Cloudflare API token"
              class="hl-input"
            />
          </.setting_row>
        </.settings_group>

        <.settings_group
          id="dns-tls"
          title="TLS certificates"
          description={
            "Wildcard *.#{Homelab.Config.base_domain()} from Let's Encrypt, issued over DNS-01."
          }
        >
          <.setting_row
            id="setting-dns-acme-email"
            label="ACME email"
            help="Let's Encrypt registers the certificate account with this address. An account Traefik already holds keeps the address it was registered with."
          >
            <input
              type="email"
              id="dns-acme-email"
              name={"dns[#{Homelab.Infrastructure.acme_email_setting()}]"}
              value={@acme_email}
              placeholder="you@example.com"
              aria-label="ACME email"
              aria-invalid={@acme_email_error && "true"}
              class="hl-input"
            />
            <:note :if={@acme_email_error}>
              <span id="dns-acme-email-error" class="hl-ink-error">{@acme_email_error}</span>
            </:note>
            <:note :if={!@acme_email_error and !@acme_email_saved?}>
              <.state id="dns-acme-email-missing" tone="warning">
                Certificates are not requested until this is set.
              </.state>
            </:note>
          </.setting_row>
          <.setting_row
            id="setting-dns-acme-source"
            label="DNS-01 credential"
            help={acme_source_detail(@acme_token_source)}
          >
            <.pill id="dns-acme-source" tone={if(@acme_token_source, do: "success", else: "warning")}>
              {acme_source_label(@acme_token_source)}
            </.pill>
          </.setting_row>
          <.setting_row
            id="setting-dns-acme-token"
            label="ACME DNS API token"
            help="Optional. Needs Zone:Read and Zone:DNS:Edit. Set it only when the Cloudflare token cannot edit DNS records; a registrar-only token is often read-only and Let's Encrypt rejects it."
          >
            <input
              id="dns-acme-dns-api-token"
              type="password"
              name="dns[acme_dns_api_token]"
              phx-update="ignore"
              placeholder={if(@acme_token_set?, do: "••••••••", else: "Leave blank to reuse")}
              aria-label="ACME DNS API token"
              class="hl-input"
            />
          </.setting_row>
        </.settings_group>

        <.settings_group id="dns-internal" title="Internal DNS">
          <.setting_row
            id="setting-dns-internal-provider"
            label="Provider"
            help="Manages LAN DNS records so your services resolve inside the network without hairpin NAT."
          >
            <select
              id="dns-internal-provider-select"
              name="dns[internal_dns_provider]"
              aria-label="Internal DNS provider"
              class="hl-input"
            >
              <option value="">None</option>
              <option
                :for={mod <- Enum.filter(@dns_provider_options, &(&1.scope() == :internal))}
                value={mod.driver_id()}
                selected={@selected_internal_dns == mod.driver_id()}
              >
                {mod.display_name()}
              </option>
            </select>
          </.setting_row>
        </.settings_group>

        <.settings_group id="dns-unifi" title="UniFi Network">
          <.setting_row id="setting-dns-unifi-host" label="Controller URL">
            <input
              type="url"
              id="dns-unifi-host"
              name="dns[unifi_host]"
              value={@unifi_host}
              placeholder="https://192.168.1.1"
              aria-label="Controller URL"
              class="hl-input hl-mono"
            />
          </.setting_row>
          <.setting_row id="setting-dns-unifi-key" label="API key">
            <input
              id="dns-unifi-api-key"
              type="password"
              name="dns[unifi_api_key]"
              phx-update="ignore"
              placeholder={if(@unifi_api_key_set?, do: "••••••••", else: "UniFi API key")}
              aria-label="UniFi API key"
              class="hl-input"
            />
          </.setting_row>
          <.setting_row id="setting-dns-unifi-site" label="Site">
            <input
              type="text"
              id="dns-unifi-site"
              name="dns[unifi_site]"
              value={@unifi_site}
              placeholder="default"
              aria-label="Site"
              class="hl-input"
            />
          </.setting_row>
          <.setting_row id="setting-dns-unifi-api-version" label="API version">
            <select
              id="dns-unifi-api-version"
              name="dns[unifi_api_version]"
              aria-label="API version"
              class="hl-input"
            >
              <option value="auto" selected={@unifi_api_version == "auto"}>Auto-detect</option>
              <option value="new" selected={@unifi_api_version == "new"}>New (10.1+)</option>
              <option value="legacy" selected={@unifi_api_version == "legacy"}>
                Legacy (8.x+)
              </option>
            </select>
          </.setting_row>
          <.setting_row
            id="setting-dns-unifi-skip-tls"
            label="Skip TLS verification"
            help="For a controller with a self-signed certificate."
          >
            <.form_switch
              id="dns-unifi-skip-tls-verify"
              name="dns[unifi_skip_tls_verify]"
              checked={@unifi_skip_tls_verify == "true"}
              label="Skip TLS verification"
            />
          </.setting_row>
        </.settings_group>

        <%!-- Which of this host's addresses every A record points at. Offered as a choice
              rather than detected, because a multi-homed host has no single right answer:
              sending clients to the LAN, a VPN or a management network is a decision about
              the network, not a fact about it. Interfaces are named because
              `192.168.0.0/22` and `10.244.0.0/16` do not say which is which, and that is
              the whole distinction being made. --%>
        <.settings_group id="dns-record-address" title="Record address">
          <.setting_row
            id="setting-dns-publish-address"
            label="Point records at"
            help="Every app's A record points here. Docker bridges are excluded."
          >
            <select
              id="dns-publish-address"
              name={"dns[#{Homelab.Networking.publish_address_setting()}]"}
              aria-label="Point records at"
              class="hl-input"
            >
              <option value="" selected={@dns_publish_address in [nil, ""]}>
                Detect automatically{if @detected_publish_address,
                  do: " — #{@detected_publish_address}",
                  else: ""}
              </option>
              <option
                :for={address <- @host_addresses}
                value={address.address}
                selected={@dns_publish_address == address.address}
              >
                {address.interface} — {address.address} ({address.cidr})
              </option>
            </select>
            <%!-- A stored address the host no longer holds resolves to nothing, so
                  `host_ip/0` falls back to detection. Say so, or the page shows a
                  selection that is not what is being published. --%>
            <:note :if={@dns_publish_address not in [nil, ""] and stale_publish_address?(assigns)}>
              <.state id="dns-publish-address-stale" tone="warning">
                {@dns_publish_address} is not on this host any more — records are using {@detected_publish_address ||
                  "no address"} until you pick another.
              </.state>
            </:note>
          </.setting_row>
        </.settings_group>

        <.settings_group id="dns-pihole" title="Pi-hole (fallback)">
          <.setting_row id="setting-dns-pihole-url" label="Pi-hole URL">
            <input
              type="url"
              id="dns-pihole-url"
              name="dns[pihole_url]"
              value={@pihole_url}
              placeholder="http://192.168.1.2:8053"
              aria-label="Pi-hole URL"
              class="hl-input hl-mono"
            />
          </.setting_row>
          <.setting_row id="setting-dns-pihole-key" label="API key">
            <input
              id="dns-pihole-api-key"
              type="password"
              name="dns[pihole_api_key]"
              phx-update="ignore"
              placeholder={if(@pihole_api_key_set?, do: "••••••••", else: "Pi-hole API key")}
              aria-label="Pi-hole API key"
              class="hl-input"
            />
          </.setting_row>
        </.settings_group>
      </.form>

      <%!-- A blank secret field means "unchanged" (the value is never rendered), so these
            are the only way to remove a stored credential — including one already revoked
            at the provider. Each is offered whenever it is stored, whichever provider uses
            it, or none. --%>
      <.settings_group
        :if={@cloudflare_token_set? or @acme_token_set?}
        id="dns-danger"
        title="Danger"
        danger
      >
        <.setting_row
          :if={@cloudflare_token_set?}
          id="setting-dns-clear-cloudflare"
          label="Clear the Cloudflare API token"
          help={clear_cloudflare_help(@acme_token_source)}
        >
          <button
            type="button"
            id="clear-cloudflare-api-token"
            phx-click="clear_setting"
            phx-value-key="cloudflare_api_token"
            data-confirm="Remove the stored Cloudflare API token?"
            class="hl-btn hl-btn-danger"
          >
            Clear stored token
          </button>
        </.setting_row>
        <.setting_row
          :if={@acme_token_set?}
          id="setting-dns-clear-acme"
          label="Clear the ACME DNS API token"
          help={clear_acme_help(@acme_token_source, @cloudflare_token_set?)}
        >
          <button
            type="button"
            id="clear-acme-dns-api-token"
            phx-click="clear_setting"
            phx-value-key="acme_dns_api_token"
            class="hl-btn hl-btn-danger"
          >
            Clear stored token
          </button>
        </.setting_row>
      </.settings_group>
    </div>
    """
  end

  # A switch that posts with the form. `<.switch>` is a button driven by its own event;
  # this is the checkbox itself, after a hidden input that posts "false" while it is
  # unchecked, so the DNS save can tell "off" from "not on screen" (a box inside a hidden
  # section posts nothing). The drawn switch follows the checkbox through `peer-checked`.
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, required: true
  attr :label, :string, required: true

  defp form_switch(assigns) do
    ~H"""
    <input type="hidden" name={@name} value="false" />
    <label class="inline-flex cursor-pointer">
      <input
        type="checkbox"
        id={@id}
        name={@name}
        value="true"
        role="switch"
        checked={@checked}
        aria-label={@label}
        class="peer sr-only"
      />
      <span
        class={[
          "hl-switch",
          "peer-checked:border-primary peer-checked:bg-primary",
          "peer-checked:after:bg-primary-content peer-checked:after:[transform:translateX(16px)]",
          "peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2",
          "peer-focus-visible:outline-primary-text"
        ]}
        aria-hidden="true"
      >
      </span>
    </label>
    """
  end

  defp stale_publish_address?(assigns) do
    not Enum.any?(assigns.host_addresses, &(&1.address == assigns.dns_publish_address))
  end

  @public_help "Manages external DNS records so your domains resolve from the internet."

  defp public_provider_help("cloudflare", "cloudflare"),
    do: @public_help <> " Uses the Cloudflare API token above."

  defp public_provider_help(_public, _registrar), do: @public_help

  defp acme_source_label(:env), do: "TRAEFIK_DNS_API_TOKEN"
  defp acme_source_label(:acme_setting), do: "ACME DNS API token"
  defp acme_source_label(:cloudflare_setting), do: "Cloudflare API token"
  defp acme_source_label(nil), do: "None"

  defp acme_source_detail(:env),
    do:
      "The TRAEFIK_DNS_API_TOKEN environment variable. Set at boot, it takes precedence " <>
        "over anything stored here."

  defp acme_source_detail(:acme_setting),
    do: "Set explicitly for ACME, so the Cloudflare token above is left for DNS records."

  defp acme_source_detail(:cloudflare_setting),
    do:
      "The same token used for DNS records. Let's Encrypt needs Zone:Read and " <>
        "Zone:DNS:Edit; if either is missing, set a dedicated token below."

  defp acme_source_detail(nil),
    do:
      "TLS is not being issued. Add a Cloudflare API token above, or a dedicated one " <>
        "below. The proxy retries every 5 minutes, so no restart is needed."

  defp clear_cloudflare_help(:cloudflare_setting),
    do:
      "Removes it from this instance. Registrar sync and public DNS records stop, and so " <>
        "do certificates unless a dedicated ACME token is set."

  defp clear_cloudflare_help(_source),
    do: "Removes it from this instance. Registrar sync and public DNS records stop."

  defp clear_acme_help(:env, _cloudflare_set?),
    do: "Removes it from this instance. Certificates keep using TRAEFIK_DNS_API_TOKEN."

  defp clear_acme_help(_source, true),
    do: "Removes it from this instance. Certificates fall back to the Cloudflare API token."

  defp clear_acme_help(_source, false),
    do: "Removes it from this instance. With no other token, certificates stop being issued."
end
