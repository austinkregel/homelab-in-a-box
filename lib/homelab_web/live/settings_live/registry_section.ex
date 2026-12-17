defmodule HomelabWeb.SettingsLive.RegistrySection do
  @moduledoc """
  The Registry section of Settings: the self-hosted image registry and its docker.io
  pull-through mirror — credentials, the switch that provisions them, and the commands
  each node runs to use them.
  """
  use HomelabWeb, :html

  attr :registry_enabled?, :boolean, required: true
  attr :registry_username, :string, required: true
  attr :registry_password_set?, :boolean, required: true
  attr :registry_mirror_enabled?, :boolean, required: true
  attr :registry_host_ip, :string, required: true
  attr :registry_host, :string, required: true
  attr :registry_mirror_host, :string, required: true

  def section(assigns) do
    ~H"""
    <div class="p-4">
      <div class="flex items-center justify-between mb-4">
        <div>
          <h2 class="text-lg font-semibold text-base-content">Self-hosted registry</h2>
          <p class="text-sm text-base-content/50">
            Push images your Swarm nodes pull locally, plus a Docker Hub pull-through cache.
          </p>
        </div>
        <span class={[
          "text-xs font-semibold rounded-full px-3 py-1",
          if(@registry_enabled?,
            do: "bg-success/15 text-success",
            else: "bg-base-content/10 text-base-content/50"
          )
        ]}>
          {if(@registry_enabled?, do: "Running", else: "Disabled")}
        </span>
      </div>

      <div class="space-y-4">
        <div class="rounded-lg border border-warning/20 bg-warning/5 p-4 text-xs text-base-content/70 space-y-1">
          <p>
            Requires a wildcard <code>*.{Homelab.Config.base_domain()}</code>
            TLS cert, which needs a DNS-01 credential — see
            <.link navigate={~p"/settings?section=dns"} class="link link-hover text-primary">
              DNS &amp; Domains
            </.link>
            for the one in effect.
          </p>
          <p>The pull-through mirror caches <strong>docker.io only</strong> — not GHCR/ECR/quay.</p>
        </div>

        <div class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">Credentials & options</h3>
          <.form
            for={%{}}
            id="self-hosted-registry-form"
            phx-submit="save_self_hosted_registry"
            class="space-y-4"
          >
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Username</label>
              <input
                type="text"
                name="registry[username]"
                value={@registry_username}
                placeholder="registry user"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Password</label>
              <input
                type="password"
                name="registry[password]"
                placeholder={if(@registry_password_set?, do: "••••••••", else: "set a password")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Host IP (optional — for auto DNS records)
              </label>
              <input
                type="text"
                name="registry[host_ip]"
                value={@registry_host_ip}
                placeholder="203.0.113.10"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <label class="flex items-center gap-2 text-sm text-base-content/70">
              <input
                type="checkbox"
                name="registry[mirror_enabled]"
                value="true"
                checked={@registry_mirror_enabled?}
                class="rounded"
              /> Also run the docker.io pull-through mirror
            </label>
            <.button
              type="submit"
              label="Save"
              class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
            />
          </.form>
        </div>

        <div class="rounded-lg border border-base-content/[0.06] p-4 flex items-center gap-3">
          <button
            :if={!@registry_enabled?}
            type="button"
            phx-click="enable_registry"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
          >
            Enable & provision
          </button>
          <button
            :if={@registry_enabled?}
            type="button"
            phx-click="disable_registry"
            class="px-4 py-2 rounded-lg bg-error/90 text-error-content text-sm font-medium cursor-pointer"
          >
            Disable
          </button>
        </div>

        <div class="rounded-lg border border-base-content/[0.06] p-4 text-xs space-y-3">
          <h3 class="text-sm font-semibold text-base-content">Node operator instructions</h3>
          <div>
            <p class="text-base-content/50 mb-1">Log in and push from any machine:</p>
            <pre class="bg-base-300 rounded p-2 overflow-x-auto">{"docker login #{@registry_host}\ndocker tag myimage #{@registry_host}/myimage:latest\ndocker push #{@registry_host}/myimage:latest"}</pre>
          </div>
          <div>
            <p class="text-base-content/50 mb-1">
              To use the mirror, add to each node's <code>/etc/docker/daemon.json</code>
              (then <code>systemctl restart docker</code>) — this step is manual per node:
            </p>
            <pre class="bg-base-300 rounded p-2 overflow-x-auto">{"{ \"registry-mirrors\": [\"https://#{@registry_mirror_host}\"] }"}</pre>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
