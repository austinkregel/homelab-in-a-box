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
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">Authentication</h2>

      <div class="rounded-lg border border-warning/20 bg-warning/10 px-3 py-2.5 mb-4 max-w-md">
        <p class="text-[11px] text-base-content/70 leading-snug">
          Setting an issuer and client ID turns OIDC enforcement ON for every route. If the
          provider is unreachable or the client is wrong, the only way back in is
          <strong>break-glass</strong>
          — arm it before you save, or you can be locked out of
          the page that would fix this. Discovery is checked on save for exactly that reason.
        </p>
      </div>

      <.form
        for={%{}}
        as={:oidc}
        id="oidc-form"
        phx-submit="save_oidc"
        class="space-y-4 max-w-md"
      >
        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1.5">OIDC Issuer URL</label>
          <input
            type="url"
            name="oidc[issuer]"
            value={@oidc_issuer}
            placeholder="https://auth.example.com"
            class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3"
          />
          <p class="text-[10px] text-base-content/40 mt-1">
            The base URL only. Discovery appends <code>/.well-known/openid-configuration</code>
            itself, so don't include it.
          </p>
        </div>
        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1.5">Client ID</label>
          <input
            type="text"
            name="oidc[client_id]"
            value={@oidc_client_id}
            class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3"
          />
        </div>
        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1.5">Client Secret</label>
          <input
            type="password"
            name="oidc[client_secret]"
            value=""
            placeholder={
              if @oidc_client_secret_placeholder != "", do: "•••••••• (unchanged)", else: "secret"
            }
            class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3"
          />
          <p class="text-[10px] text-base-content/40 mt-1">
            Stored encrypted. Leave blank to keep the existing one.
          </p>
        </div>

        <div class="rounded-lg bg-base-200/60 px-3 py-2">
          <p class="text-[10px] text-base-content/50 leading-snug">
            Register this exact redirect URI with the provider — OIDC compares it
            byte-for-byte:
          </p>
          <code class="text-[11px] font-mono text-base-content break-all">
            {@oidc_redirect_uri}
          </code>
        </div>

        <div
          :if={@oidc_check}
          class={[
            "rounded-lg px-3 py-2 text-xs",
            if(@oidc_check.ok?,
              do: "border border-success/20 bg-success/5 text-success",
              else: "border border-error/20 bg-error/5 text-error"
            )
          ]}
        >
          {@oidc_check.message}
        </div>

        <div class="flex gap-3">
          <.button
            type="submit"
            label="Save"
            class="px-4 py-2.5 rounded-lg bg-primary text-primary-content text-sm font-medium"
          />
          <button
            type="button"
            phx-click="test_oidc"
            class="px-4 py-2.5 rounded-lg text-sm font-medium text-base-content/60 hover:text-base-content hover:bg-base-content/5 transition-colors cursor-pointer"
          >
            Test discovery
          </button>
        </div>
      </.form>

      <div class="mt-8 pt-6 border-t border-base-content/5">
        <h3 class="text-sm font-semibold text-base-content mb-1.5">Forward authentication</h3>
        <p class="text-xs text-base-content/50 mb-4 max-w-md leading-snug">
          The endpoint Traefik asks about each request on a route set to <strong>Reverse proxy — SSO</strong>. This is a separate component from the
          OIDC provider above: it answers a subrequest with 200 or 401 from a session
          cookie, which an OIDC authorization server does not do on its own.
        </p>

        <.form
          for={%{}}
          as={:forward_auth}
          id="forward-auth-form"
          phx-submit="save_forward_auth"
          class="space-y-3 max-w-md"
        >
          <div>
            <input
              type="text"
              name="forward_auth[forward_auth_address]"
              value={@forward_auth_address}
              placeholder={Homelab.Config.default_forward_auth_address()}
              class="w-full rounded-lg bg-base-200 border-0 text-sm font-mono text-base-content py-2.5 px-3 placeholder:text-base-content/25 focus:ring-2 focus:ring-primary/50"
            />
            <p class="text-[10px] text-base-content/40 mt-1">
              Blank restores the default shown above. Traefik fails closed on an
              unreachable endpoint, so a route set to SSO returns 502/500 rather than
              serving unauthenticated traffic.
            </p>
          </div>

          <.button
            type="submit"
            label="Save"
            class="px-4 py-2.5 rounded-lg bg-primary text-primary-content text-sm font-medium"
          />
        </.form>
      </div>
    </div>
    """
  end
end
