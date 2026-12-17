defmodule HomelabWeb.SettingsLive.DnsSection do
  @moduledoc """
  The DNS & Domains section of Settings: the registrar, the public and internal DNS
  providers with their credentials, the DNS-01 credential TLS issuance uses, and the
  host address every record points at.
  """
  use HomelabWeb, :html

  attr :registrar_options, :list, required: true
  attr :dns_provider_options, :list, required: true
  attr :selected_registrar, :string, required: true
  attr :selected_public_dns, :string, required: true
  attr :selected_internal_dns, :string, required: true
  attr :cloudflare_token_set?, :boolean, required: true
  attr :acme_token_set?, :boolean, required: true
  attr :acme_token_source, :atom, required: true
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
    <div class="p-4 space-y-6">
      <%!-- `phx-change` was missing entirely, so the three `:if`-gated credential blocks
            below (Cloudflare token, the Namecheap fields, the internal-DNS fields) never
            appeared until AFTER a save reloaded the section. The operator's first save
            therefore set a registrar with no credentials, and was told it worked. --%>
      <.form
        for={%{}}
        id="dns-settings-form"
        phx-change="dns_selection_changed"
        phx-submit="save_dns"
        class="space-y-6"
      >
        <%!-- Registrar --%>
        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">Domain Registrar</h2>
          <p class="text-sm text-base-content/50 mb-4">
            Sync your domain list from a registrar to automatically create DNS zones.
          </p>
          <div class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Registrar Provider
              </label>
              <select
                name="dns[registrar]"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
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
            </div>
            <div :if={@selected_registrar == "cloudflare"}>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Cloudflare API Token
              </label>
              <input
                type="password"
                name="dns[cloudflare_api_token]"
                placeholder={if(@cloudflare_token_set?, do: "••••••••", else: "Enter API token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
              <p class="text-xs text-base-content/35 mt-1">
                Used for both registrar sync and public DNS record management.
              </p>
              <%!-- A blank secret field means "unchanged" (the value is never rendered),
                    so this is the only way to actually remove a stored credential —
                    including one already revoked at the provider. --%>
              <button
                :if={@cloudflare_token_set?}
                type="button"
                phx-click="clear_setting"
                phx-value-key="cloudflare_api_token"
                data-confirm="Remove the stored Cloudflare API token?"
                class="mt-1 text-xs text-error/70 hover:text-error transition-colors cursor-pointer"
              >
                Clear stored token
              </button>
            </div>

            <div :if={@selected_registrar == "namecheap"} class="space-y-3">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                  API Username
                </label>
                <input
                  type="text"
                  name="dns[namecheap_api_user]"
                  value={@namecheap_api_user}
                  placeholder="Your Namecheap username"
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                  API Key
                </label>
                <input
                  type="password"
                  name="dns[namecheap_api_key]"
                  placeholder={
                    if(@namecheap_api_key_set?, do: "••••••••", else: "Enter Namecheap API key")
                  }
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                  Whitelisted Client IP
                </label>
                <input
                  type="text"
                  name="dns[namecheap_client_ip]"
                  value={@namecheap_client_ip}
                  placeholder="e.g. 203.0.113.5"
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
                />
                <p class="text-xs text-base-content/35 mt-1">
                  The IP address whitelisted in your Namecheap API settings.
                </p>
              </div>
              <label class="flex items-center gap-2 cursor-pointer">
                <input
                  type="checkbox"
                  name="dns[namecheap_use_sandbox]"
                  value="true"
                  checked={@namecheap_use_sandbox == "true"}
                  class="rounded border-base-content/20"
                />
                <span class="text-sm text-base-content/60">
                  Use sandbox API (for testing)
                </span>
              </label>
            </div>
          </div>
        </div>

        <hr class="border-base-content/[0.06]" />

        <%!-- Public DNS --%>
        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">Public DNS Provider</h2>
          <p class="text-sm text-base-content/50 mb-4">
            Manages external DNS records so your domains resolve from the internet.
          </p>
          <div class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Provider
              </label>
              <select
                name="dns[public_dns_provider]"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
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
            </div>
            <div :if={@selected_public_dns == "cloudflare" and @selected_registrar != "cloudflare"}>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Cloudflare API Token
              </label>
              <input
                type="password"
                name="dns[cloudflare_api_token]"
                placeholder={if(@cloudflare_token_set?, do: "••••••••", else: "Enter API token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
              <p class="text-xs text-base-content/35 mt-1">
                Required to create and manage DNS records via the Cloudflare API.
              </p>
            </div>
            <p
              :if={@selected_public_dns == "cloudflare" and @selected_registrar == "cloudflare"}
              class="text-xs text-base-content/50"
            >
              Using the Cloudflare API token configured in the registrar section above.
            </p>
          </div>
        </div>

        <hr class="border-base-content/[0.06]" />

        <%!-- TLS / ACME --%>
        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">TLS Certificates</h2>
          <p class="text-sm text-base-content/50 mb-4">
            The reverse proxy requests a wildcard <code>*.{Homelab.Config.base_domain()}</code>
            certificate from Let's Encrypt over the DNS-01 challenge, using Cloudflare.
            Without a token it is never provisioned and nothing is reachable by name.
          </p>

          <div class={[
            "rounded-lg border p-4 mb-4",
            @acme_token_source && "border-success/20 bg-success/5",
            is_nil(@acme_token_source) && "border-warning/20 bg-warning/5"
          ]}>
            <div class="flex items-center gap-2 mb-1">
              <.icon
                name={
                  if(@acme_token_source,
                    do: "hero-check-circle-solid",
                    else: "hero-exclamation-triangle-solid"
                  )
                }
                class={[
                  "size-4",
                  @acme_token_source && "text-success",
                  is_nil(@acme_token_source) && "text-warning"
                ]}
              />
              <span class="text-sm font-medium text-base-content">
                {acme_source_label(@acme_token_source)}
              </span>
            </div>
            <p class="text-xs text-base-content/50">
              {acme_source_detail(@acme_token_source)}
            </p>
          </div>

          <div class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                ACME DNS API Token
              </label>
              <input
                type="password"
                name="dns[acme_dns_api_token]"
                placeholder={if(@acme_token_set?, do: "••••••••", else: "Leave blank to reuse")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
              <p class="text-xs text-base-content/35 mt-1">
                Optional. Needs <code>Zone:Read</code>
                and <code>Zone:DNS:Edit</code>. Set this only when the
                Cloudflare token above cannot edit DNS records — a registrar-only token
                is often read-only, and Let's Encrypt will reject it.
              </p>
              <button
                :if={@acme_token_set?}
                type="button"
                id="clear-acme-dns-api-token"
                phx-click="clear_setting"
                phx-value-key="acme_dns_api_token"
                class="text-xs text-error/70 hover:text-error mt-1.5 transition-colors"
              >
                Clear
              </button>
            </div>
          </div>
        </div>

        <hr class="border-base-content/[0.06]" />

        <%!-- Internal DNS --%>
        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">Internal DNS Provider</h2>
          <p class="text-sm text-base-content/50 mb-4">
            Manages LAN DNS records so your services resolve internally without hairpin NAT.
          </p>
          <div class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Provider
              </label>
              <select
                name="dns[internal_dns_provider]"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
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
            </div>

            <%!-- UniFi settings --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4 space-y-3">
              <h3 class="text-sm font-semibold text-base-content flex items-center gap-2">
                <.icon name="hero-wifi" class="size-4 text-primary" /> UniFi Network
              </h3>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  Controller URL
                </label>
                <input
                  type="url"
                  name="dns[unifi_host]"
                  value={@unifi_host}
                  placeholder="https://192.168.1.1"
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  API Key
                </label>
                <input
                  type="password"
                  name="dns[unifi_api_key]"
                  placeholder={if(@unifi_api_key_set?, do: "••••••••", else: "UniFi API key")}
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div class="grid grid-cols-2 gap-3">
                <div>
                  <label class="block text-xs font-medium text-base-content/60 mb-1">Site</label>
                  <input
                    type="text"
                    name="dns[unifi_site]"
                    value={@unifi_site}
                    placeholder="default"
                    class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                  />
                </div>
                <div>
                  <label class="block text-xs font-medium text-base-content/60 mb-1">
                    API Version
                  </label>
                  <select
                    name="dns[unifi_api_version]"
                    class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                  >
                    <option value="auto" selected={@unifi_api_version == "auto"}>
                      Auto-detect
                    </option>
                    <option value="new" selected={@unifi_api_version == "new"}>
                      New (10.1+)
                    </option>
                    <option value="legacy" selected={@unifi_api_version == "legacy"}>
                      Legacy (8.x+)
                    </option>
                  </select>
                </div>
              </div>
              <label class="flex items-center gap-2 cursor-pointer">
                <input
                  type="checkbox"
                  name="dns[unifi_skip_tls_verify]"
                  value="true"
                  checked={@unifi_skip_tls_verify == "true"}
                  class="rounded border-base-content/20"
                />
                <span class="text-xs text-base-content/60">
                  Skip TLS verification (for self-signed certs)
                </span>
              </label>
            </div>

            <%!-- Which of this host's addresses every A record points at. Offered as a
                  choice rather than detected, because a multi-homed host has no single
                  right answer: sending clients to the LAN, a VPN or a management network
                  is a decision about the network, not a fact about it. Interfaces are
                  named because `192.168.0.0/22` and `10.244.0.0/16` do not say which is
                  which, and that is the whole distinction being made. --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4 space-y-3">
              <h3 class="text-sm font-semibold text-base-content flex items-center gap-2">
                <.icon name="hero-map-pin" class="size-4 text-primary" /> Record address
              </h3>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  Point records at
                </label>
                <select
                  id="dns-publish-address"
                  name={"dns[#{Homelab.Networking.publish_address_setting()}]"}
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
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
                <p class="text-[11px] text-base-content/40 mt-1 leading-relaxed">
                  Every app's A record resolves to this. Docker's own bridges are left out —
                  nothing outside this host can reach one.
                </p>
                <%!-- A stored address the host no longer holds resolves to nothing, so
                      `host_ip/0` falls back to detection. Say so, or the page shows a
                      selection that is not what is being published. --%>
                <p
                  :if={@dns_publish_address not in [nil, ""] and stale_publish_address?(assigns)}
                  class="text-[11px] text-warning mt-1 leading-relaxed"
                >
                  {@dns_publish_address} is not on this host any more — records are using {@detected_publish_address ||
                    "no address"} until you pick another.
                </p>
              </div>
            </div>

            <%!-- Pi-hole settings --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4 space-y-3">
              <h3 class="text-sm font-semibold text-base-content flex items-center gap-2">
                <.icon name="hero-shield-check" class="size-4 text-warning" /> Pi-hole (fallback)
              </h3>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  Pi-hole URL
                </label>
                <input
                  type="url"
                  name="dns[pihole_url]"
                  value={@pihole_url}
                  placeholder="http://192.168.1.2:8053"
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  API Key
                </label>
                <input
                  type="password"
                  name="dns[pihole_api_key]"
                  placeholder={if(@pihole_api_key_set?, do: "••••••••", else: "Pi-hole API key")}
                  class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50"
                />
              </div>
            </div>
          </div>
        </div>

        <div class="pt-2">
          <.button
            type="submit"
            label="Save DNS Settings"
            class="px-5 py-2.5 rounded-lg bg-primary text-primary-content text-sm font-semibold shadow-md shadow-primary/25 hover:shadow-lg hover:shadow-primary/30 transition-all cursor-pointer"
          />
        </div>
      </.form>
    </div>
    """
  end

  defp stale_publish_address?(assigns) do
    not Enum.any?(assigns.host_addresses, &(&1.address == assigns.dns_publish_address))
  end

  defp acme_source_label(:env), do: "Using the TRAEFIK_DNS_API_TOKEN environment variable"
  defp acme_source_label(:acme_setting), do: "Using the ACME DNS API token below"
  defp acme_source_label(:cloudflare_setting), do: "Using the Cloudflare API token above"
  defp acme_source_label(nil), do: "No DNS-01 credential — TLS is not being issued"

  defp acme_source_detail(:env),
    do: "An environment variable set at boot takes precedence over anything stored here."

  defp acme_source_detail(:acme_setting),
    do: "Set explicitly for ACME, so the Cloudflare token above is left for DNS records."

  defp acme_source_detail(:cloudflare_setting),
    do:
      "The same token used for DNS records. Let's Encrypt needs Zone:Read and " <>
        "Zone:DNS:Edit — if it is missing either, set a dedicated token below."

  defp acme_source_detail(nil),
    do:
      "Add a Cloudflare API token above, or a dedicated one below. The proxy retries " <>
        "every 5 minutes, so no restart is needed."
end
