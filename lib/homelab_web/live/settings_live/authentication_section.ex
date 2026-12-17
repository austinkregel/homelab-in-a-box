defmodule HomelabWeb.SettingsLive.AuthenticationSection do
  @moduledoc """
  The Authentication section of Settings: the OIDC provider, the result of its last
  discovery check, and the forward-auth endpoint Traefik asks about SSO routes.
  """
  use HomelabWeb, :html

  attr :oidc_issuer, :string, required: true
  attr :oidc_client_id, :string, required: true
  attr :oidc_client_secret_placeholder, :string, required: true
  attr :oidc_redirect_uri, :string, required: true
  attr :oidc_check, :map, required: true, doc: "`%{ok?: boolean, message: string}` or nil"
  attr :forward_auth_address, :string, required: true

  def section(assigns) do
    assigns =
      assign(
        assigns,
        :default_forward_auth_address,
        Homelab.Config.default_forward_auth_address()
      )

    ~H"""
    <div id="authentication-section" class="hl-settings">
      <.notice
        id="oidc-lockout-warning"
        tone="warning"
        icon="hero-exclamation-triangle"
        title="Saving an issuer and client ID turns on sign-in for every route"
      >
        Arm break-glass before you save. If the provider is unreachable or the client is wrong,
        it is the only way back in.
      </.notice>

      <.form
        for={%{}}
        id="settings-form"
        phx-change="settings_change"
        phx-submit="save_settings"
        class="hl-settings"
      >
        <.settings_group id="oidc-settings" title="OIDC provider">
          <.setting_row
            id="setting-oidc-issuer"
            label="Issuer URL"
            help="The base URL only. Discovery adds /.well-known/openid-configuration."
          >
            <input
              type="url"
              id="oidc-issuer"
              name="oidc[issuer]"
              value={@oidc_issuer}
              placeholder="https://auth.example.com"
              aria-label="Issuer URL"
              class="hl-input hl-mono"
            />
          </.setting_row>
          <.setting_row id="setting-oidc-client-id" label="Client ID">
            <input
              type="text"
              id="oidc-client-id"
              name="oidc[client_id]"
              value={@oidc_client_id}
              aria-label="Client ID"
              class="hl-input hl-mono"
            />
          </.setting_row>
          <.setting_row
            id="setting-oidc-client-secret"
            label="Client secret"
            help="Stored encrypted. Leave it blank to keep the current one."
          >
            <input
              id="oidc-client-secret"
              type="password"
              name="oidc[client_secret]"
              value=""
              phx-update="ignore"
              placeholder={
                if @oidc_client_secret_placeholder != "", do: "•••••••• (unchanged)", else: "secret"
              }
              aria-label="Client secret"
              class="hl-input"
            />
          </.setting_row>
          <%!-- `setting_row` takes its help as plain text; the URI here is mono. --%>
          <div id="setting-oidc-redirect-uri" class="hl-setting">
            <div>
              <div class="hl-setting-label">Redirect URI</div>
              <div class="hl-setting-help">
                Register this exact URI with the provider; it is compared byte for byte.
                <span id="oidc-redirect-uri" class="hl-mono break-all">{@oidc_redirect_uri}</span>
              </div>
            </div>
            <div class="hl-setting-control"></div>
          </div>
          <.setting_row
            id="setting-oidc-test"
            label="Test discovery"
            help="Checks that the issuer answers at its discovery address. Saving runs the same check and is refused if it fails."
          >
            <button
              type="button"
              id="test-oidc-discovery"
              phx-click="test_oidc"
              class="hl-btn hl-btn-sm hl-btn-secondary"
            >
              Test discovery
            </button>
            <:note :if={@oidc_check}>
              <.state id="oidc-check-result" tone={if(@oidc_check.ok?, do: "success", else: "error")}>
                {@oidc_check.message}
              </.state>
            </:note>
          </.setting_row>
        </.settings_group>

        <.settings_group id="forward-auth-settings" title="Forward auth">
          <.setting_row
            id="setting-forward-auth-address"
            label="Forward auth address"
            help="Traefik asks this address about each request on a route set to SSO. While it is unreachable, those routes return 502 or 500 instead of serving without sign-in. Blank restores the default."
          >
            <input
              type="text"
              id="forward-auth-address"
              name="forward_auth[forward_auth_address]"
              value={@forward_auth_address}
              placeholder={@default_forward_auth_address}
              aria-label="Forward auth address"
              class="hl-input hl-mono"
            />
            <:note :if={@forward_auth_address == @default_forward_auth_address}>
              <span id="forward-auth-default">Default address</span>
            </:note>
          </.setting_row>
        </.settings_group>
      </.form>
    </div>
    """
  end
end
