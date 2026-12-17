defmodule HomelabWeb.SettingsLive.GeneralSection do
  @moduledoc """
  The General section of Settings: the instance name, its base domain, the extra
  wildcard certificates routes may reuse, HTTPS enforcement, the config export, and
  re-running setup.
  """
  use HomelabWeb, :html

  attr :general_form, :map, required: true
  attr :instance_name, :string, required: true
  attr :base_domain, :string, required: true
  attr :wildcard_domains, :string, required: true
  attr :tls_enforced?, :boolean, required: true

  def section(assigns) do
    ~H"""
    <div class="p-4 space-y-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">General</h2>
      <.form
        for={@general_form}
        id="settings-form"
        phx-change="settings_change"
        phx-submit="save_settings"
        class="space-y-4 max-w-md"
      >
        <div>
          <.input
            name="general[instance_name]"
            value={@instance_name}
            type="text"
            label="Instance Name"
            placeholder="My Homelab"
          />
        </div>
        <div>
          <.input
            name="general[base_domain]"
            value={@base_domain}
            type="text"
            label="Base Domain"
            placeholder="lab.example.com"
          />
        </div>
        <div>
          <.input
            name="general[wildcard_domains]"
            value={@wildcard_domains}
            type="text"
            label="Additional wildcard certificates"
            placeholder="*.example.com, *.lab.example.com"
          />
          <p class="mt-1.5 text-xs text-base-content/60">
            Comma-separated. A route exactly one label under any of these reuses that
            wildcard instead of requesting a certificate of its own.
            <span class="font-mono">*.{@base_domain}</span>
            is always included. Each entry needs your DNS token to have authority over that
            zone, since the wildcard is issued over a DNS-01 challenge.
          </p>
        </div>
      </.form>

      <div :if={@tls_enforced?} class="rounded-lg border border-error/20 bg-error/5 p-4">
        <h3 class="text-sm font-semibold text-base-content mb-2">HTTPS enforcement</h3>
        <p class="text-xs text-base-content/60 mb-2">
          A valid certificate was seen for <code>{Homelab.Config.base_domain()}</code>, so the proxy redirects all HTTP
          traffic to HTTPS. Nothing turns this off on its own — a certificate that later
          breaks raises an alert rather than quietly serving this page over plain HTTP.
        </p>
        <p class="text-xs text-base-content/60 mb-4">
          Turning it off puts the box back on plain HTTP until a valid certificate is
          observed again. Do this only to recover from a certificate you cannot fix any
          other way; anyone on your network can read traffic to this page while it is off.
        </p>
        <button
          type="button"
          id="disable-tls-enforcement"
          phx-click="disable_tls_enforcement"
          data-confirm={
            "Serve #{Homelab.Config.base_domain()} over plain HTTP until a valid " <>
              "certificate is seen again?"
          }
          class="px-3 py-2 rounded-lg bg-error/10 text-error text-xs font-semibold hover:bg-error/20 transition-colors cursor-pointer"
        >
          Stop enforcing HTTPS
        </button>
      </div>

      <div class="rounded-lg border border-base-content/[0.08] p-4">
        <h3 class="text-sm font-semibold text-base-content mb-2">Export Config</h3>
        <p class="text-xs text-base-content/60 mb-4">
          Download this instance's non-secret settings as JSON. Encrypted secrets are excluded.
        </p>
        <a
          href={~p"/settings/export"}
          download
          class="inline-flex items-center gap-2 px-4 py-2 rounded-lg text-sm font-medium text-base-content/70 hover:bg-base-content/5 cursor-pointer"
        >
          <.icon name="hero-arrow-down-tray" class="size-4" /> Export
        </a>
      </div>

      <div class="rounded-lg border border-error/20 bg-error/5 p-4">
        <h3 class="text-sm font-semibold text-base-content mb-2">Re-run Setup Wizard</h3>
        <p class="text-xs text-base-content/60 mb-4">
          Clears setup completion and returns to the setup wizard. While setup is
          incomplete this instance <strong>does not require anyone to log in</strong> —
          every page is served to every visitor until the wizard is finished again. Only
          an admin can do this, and only while a working OIDC provider is configured to
          finish the wizard with.
        </p>
        <button
          type="button"
          id="rerun-setup-button"
          phx-click="rerun_setup"
          data-confirm="Re-running setup turns authentication OFF for this whole instance until the wizard is finished again — anyone who can reach it will be let straight in. Continue?"
          class="inline-flex items-center gap-2 px-4 py-2 rounded-lg text-sm font-medium text-error hover:bg-error/10 transition-colors cursor-pointer"
        >
          <.icon name="hero-arrow-right" class="size-4" /> Go to Setup
        </button>
      </div>
    </div>
    """
  end
end
