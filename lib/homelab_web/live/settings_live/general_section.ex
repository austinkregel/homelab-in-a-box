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
  attr :base_domain_error, :string, default: nil
  attr :wildcard_domains, :string, required: true
  attr :tls_enforced?, :boolean, required: true

  def section(assigns) do
    assigns =
      assign(assigns,
        effective_domain: Homelab.Config.base_domain(),
        domain_warning: Homelab.SignInProvider.base_domain_warning(assigns.base_domain)
      )

    ~H"""
    <div id="general-section" class="hl-settings">
      <.form
        for={@general_form}
        id="settings-form"
        phx-change="settings_change"
        phx-submit="save_settings"
        class="hl-settings"
      >
        <.settings_group id="settings-instance" title="Instance">
          <.setting_row id="setting-instance-name" label="Instance name">
            <input
              type="text"
              id="general-instance-name"
              name="general[instance_name]"
              value={@instance_name}
              placeholder="My Homelab"
              aria-label="Instance name"
              class="hl-input"
            />
          </.setting_row>
          <.setting_row id="setting-base-domain" label="Base domain">
            <input
              type="text"
              id="general-base-domain"
              name="general[base_domain]"
              value={@base_domain}
              placeholder="lab.example.com"
              aria-label="Base domain"
              aria-invalid={@base_domain_error && "true"}
              class="hl-input hl-mono"
            />
            <:note :if={@base_domain_error}>
              <span id="general-base-domain-error" class="hl-ink-error">{@base_domain_error}</span>
            </:note>
            <:note :if={@domain_warning}>
              <.state id="general-base-domain-warning" tone="warning">{@domain_warning}</.state>
            </:note>
          </.setting_row>
          <.setting_row
            id="setting-wildcard-domains"
            label="Additional wildcard certificates"
            help={
              "Comma-separated. A route one label under any of these reuses that wildcard " <>
                "instead of getting a certificate of its own. *.#{@base_domain} is always " <>
                "included. Each one needs a DNS token with authority over its zone."
            }
          >
            <input
              type="text"
              id="general-wildcard-domains"
              name="general[wildcard_domains]"
              value={@wildcard_domains}
              placeholder="*.example.com, *.lab.example.com"
              aria-label="Additional wildcard certificates"
              class="hl-input hl-mono"
            />
          </.setting_row>
        </.settings_group>
      </.form>

      <.settings_group id="settings-https" title="HTTPS">
        <%!-- The app can only clear the enforcement latch; `CertManager` sets it. So the
             switch is live only while enforcement is on. --%>
        <.setting_row
          :if={@tls_enforced?}
          id="setting-enforce-https"
          label="Enforce HTTPS"
          help={
            "Turning it off serves #{@effective_domain} over plain HTTP until a valid " <>
              "certificate is seen again. Anyone on your network can read that traffic."
          }
        >
          <.switch
            id="disable-tls-enforcement"
            checked={true}
            label="Enforce HTTPS"
            phx-click="disable_tls_enforcement"
            data-confirm={
              "Serve #{@effective_domain} over plain HTTP until a valid " <>
                "certificate is seen again?"
            }
          />
        </.setting_row>
        <.setting_row
          :if={!@tls_enforced?}
          id="setting-enforce-https"
          label="Enforce HTTPS"
          help={
            "Turns on by itself the first time #{@effective_domain} serves a valid " <>
              "certificate. Until then, plain HTTP is not redirected to HTTPS."
          }
        >
          <.switch id="tls-enforcement-off" checked={false} label="Enforce HTTPS" disabled />
        </.setting_row>
      </.settings_group>

      <.settings_group id="settings-configuration" title="Configuration">
        <.setting_row
          id="setting-export"
          label="Export"
          help="Non-secret settings as JSON. Encrypted secrets are left out."
        >
          <a
            id="settings-export"
            href={~p"/settings/export"}
            download
            class="hl-btn hl-btn-secondary"
          >
            <.icon name="hero-arrow-down-tray" class="hl-icon size-4" />Export
          </a>
        </.setting_row>
      </.settings_group>

      <.settings_group id="settings-danger" title="Danger" danger>
        <.setting_row
          id="setting-rerun-setup"
          label="Run the setup wizard again"
          help={
            "Clears setup completion. Needs an OIDC provider set up under Authentication " <>
              "to finish the wizard with. Until the wizard is finished again, every other " <>
              "page is closed, and only an administrator can open the wizard."
          }
        >
          <button
            type="button"
            id="rerun-setup-button"
            phx-click="rerun_setup"
            data-confirm="Every page but the wizard is closed until an administrator has finished it again. Apps keep running. Continue?"
            class="hl-btn hl-btn-danger"
          >
            Run setup again
          </button>
        </.setting_row>
      </.settings_group>
    </div>
    """
  end
end
