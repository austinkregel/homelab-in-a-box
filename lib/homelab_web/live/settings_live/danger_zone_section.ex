defmodule HomelabWeb.SettingsLive.DangerZoneSection do
  @moduledoc """
  The Danger Zone section of Settings: HTTPS enforcement, the orphan sweep mode and the
  orphans it is tracking, re-running setup, and the config export.
  """
  use HomelabWeb, :html

  attr :tls_enforced?, :boolean, required: true
  attr :sweep_mode, :string, required: true
  attr :orphans, :list, required: true

  def section(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-error mb-4">Danger Zone</h2>
      <div class="space-y-4">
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

        <div class="rounded-lg border border-error/20 bg-error/5 p-4">
          <h3 class="text-sm font-semibold text-base-content mb-2">Orphan sweep</h3>
          <p class="text-xs text-base-content/60 mb-4">
            An orphan is a managed container with no deployment record. Choose what the
            reconciler does when it finds one.
          </p>
          <div class="space-y-3">
            <label class="flex items-start gap-3 cursor-pointer">
              <input
                type="radio"
                name="sweep_mode"
                value="sever_only"
                checked={@sweep_mode == "sever_only"}
                phx-click="save_sweep_mode"
                phx-value-mode="sever_only"
                class="mt-1"
              />
              <span class="text-xs">
                <span class="font-semibold text-base-content">Sever only (default)</span>
                <span class="block text-base-content/60">
                  Orphans lose their public route and are listed below, but are never deleted automatically.
                </span>
              </span>
            </label>
            <label class="flex items-start gap-3 cursor-pointer">
              <input
                type="radio"
                name="sweep_mode"
                value="armed"
                checked={@sweep_mode == "armed"}
                phx-click="save_sweep_mode"
                phx-value-mode="armed"
                data-confirm="Arm the orphan sweep? Managed containers without a deployment record will be PERMANENTLY REMOVED after the grace period."
                class="mt-1"
              />
              <span class="text-xs">
                <span class="font-semibold text-error">Armed</span>
                <span class="block text-base-content/60">
                  Orphans are deleted after the grace period. Use only when you trust every managed label.
                </span>
              </span>
            </label>
            <label class="flex items-start gap-3 cursor-pointer">
              <input
                type="radio"
                name="sweep_mode"
                value="paused"
                checked={@sweep_mode == "paused"}
                phx-click="save_sweep_mode"
                phx-value-mode="paused"
                class="mt-1"
              />
              <span class="text-xs">
                <span class="font-semibold text-base-content">Paused</span>
                <span class="block text-base-content/60">
                  No orphan handling at all — severed routes are not re-enforced. For manual surgery.
                </span>
              </span>
            </label>
          </div>

          <div :if={@orphans != []} class="mt-4">
            <h4 class="text-xs font-semibold text-base-content mb-2">Orphaned containers</h4>
            <table class="w-full text-xs">
              <thead>
                <tr class="text-left text-base-content/50">
                  <th class="py-1 pr-2">Name</th>
                  <th class="py-1 pr-2">Container</th>
                  <th class="py-1 pr-2">Tenant / App</th>
                  <th class="py-1 pr-2">Detected</th>
                  <th class="py-1"></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={orphan <- @orphans} class="border-t border-base-content/[0.06]">
                  <td class="py-1 pr-2 font-mono">{orphan.name}</td>
                  <td class="py-1 pr-2 font-mono text-base-content/50">
                    {String.slice(orphan.id, 0, 12)}
                  </td>
                  <td class="py-1 pr-2">{orphan.tenant || "—"} / {orphan.app || "—"}</td>
                  <td class="py-1 pr-2 text-base-content/50">
                    {Calendar.strftime(orphan.detected_at, "%Y-%m-%d %H:%M")}
                  </td>
                  <td class="py-1 text-right">
                    <button
                      type="button"
                      phx-click="remove_orphan"
                      phx-value-id={orphan.id}
                      data-confirm={"Permanently remove container #{orphan.name}? This cannot be undone."}
                      class="text-error hover:underline cursor-pointer"
                    >
                      Remove now
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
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
      </div>
    </div>
    """
  end
end
