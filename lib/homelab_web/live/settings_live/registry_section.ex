defmodule HomelabWeb.SettingsLive.RegistrySection do
  @moduledoc """
  The Registry section of Settings: the self-hosted image registry and its docker.io
  pull-through mirror — credentials, the switch that provisions them, and the commands
  each node runs to use them.
  """
  use HomelabWeb, :html

  attr :registry_enabled?, :boolean, required: true

  attr :registry_state, :any,
    required: true,
    doc: "`Registry.status/0`: :running, :stopped, :absent or {:error, reason}"

  attr :registry_username, :string, required: true
  attr :registry_password_set?, :boolean, required: true
  attr :registry_mirror_enabled?, :boolean, required: true
  attr :registry_host_ip, :string, required: true
  attr :registry_host, :string, required: true
  attr :registry_mirror_host, :string, required: true

  def section(assigns) do
    ~H"""
    <div class="hl-settings">
      <div id="registry-requirements" class="hl-notice hl-warning" role="note">
        <.icon name="hero-exclamation-triangle" class="hl-icon size-4" />
        <div>
          <p>
            Needs a wildcard TLS certificate for <code class="hl-mono">*.{Homelab.Config.base_domain()}</code>, issued with a DNS-01
            credential from <.link
              id="registry-dns-link"
              navigate={~p"/settings?section=dns"}
              class="text-primary-text underline"
            >DNS &amp; Domains</.link>.
          </p>
          <p>The pull-through mirror caches docker.io only, not GHCR, ECR or quay.</p>
        </div>
      </div>

      <.form for={%{}} id="settings-form" phx-change="settings_change" phx-submit="save_settings">
        <.settings_group id="registry-self-hosted" title="Self-hosted registry">
          <.setting_row
            id="registry-status"
            label="Registry"
            help={"Images are pushed to and pulled from #{@registry_host}."}
          >
            <div class="hl-row flex-nowrap justify-end">
              <.pill id="registry-state" tone={state_tone(@registry_state, @registry_enabled?)}>
                {state_label(@registry_state)}
              </.pill>
              <button
                :if={!@registry_enabled?}
                id="registry-enable"
                type="button"
                phx-click="enable_registry"
                class="hl-btn hl-btn-primary"
              >
                Enable &amp; provision
              </button>
            </div>
            <:note :if={match?({:error, _}, @registry_state)}>
              <.state id="registry-state-error" tone="warning">
                Docker could not be asked: {state_error(@registry_state)}
              </.state>
            </:note>
          </.setting_row>

          <.setting_row label="Username">
            <input
              id="registry-username"
              type="text"
              name="registry[username]"
              value={@registry_username}
              placeholder="registry user"
              aria-label="Username"
              class="hl-input"
            />
          </.setting_row>

          <.setting_row label="Password">
            <input
              id="registry-password"
              type="password"
              name="registry[password]"
              phx-update="ignore"
              placeholder={if(@registry_password_set?, do: "••••••••", else: "set a password")}
              aria-label="Password"
              class="hl-input"
            />
          </.setting_row>

          <.setting_row
            label="Host IP"
            help="Used to create the registry's DNS records. Leave it empty to create the A records yourself."
          >
            <input
              id="registry-host-ip"
              type="text"
              name="registry[host_ip]"
              value={@registry_host_ip}
              placeholder="203.0.113.10"
              aria-label="Host IP"
              class="hl-input hl-mono"
            />
          </.setting_row>

          <.setting_row
            label="Run the docker.io pull-through mirror"
            help={"Also serves #{@registry_mirror_host}. Every node opts in by hand; see Node setup."}
          >
            <.form_switch
              id="registry-mirror-enabled"
              name="registry[mirror_enabled]"
              checked={@registry_mirror_enabled?}
              label="Run the docker.io pull-through mirror"
            />
          </.setting_row>
        </.settings_group>
      </.form>

      <.settings_group id="registry-node-setup" title="Node setup">
        <.instruction_row id="registry-push-commands" label="Push from any machine">
          <div class="hl-mono">docker login {@registry_host}</div>
          <div class="hl-mono">docker tag myimage {@registry_host}/myimage:latest</div>
          <div class="hl-mono">docker push {@registry_host}/myimage:latest</div>
        </.instruction_row>
        <.instruction_row id="registry-mirror-config" label="Use the mirror">
          Add this to /etc/docker/daemon.json on each node, then restart Docker.
          <div class="hl-mono">
            {"{ \"registry-mirrors\": [\"https://#{@registry_mirror_host}\"] }"}
          </div>
        </.instruction_row>
      </.settings_group>

      <.settings_group :if={@registry_enabled?} id="registry-danger" title="Danger" danger>
        <.setting_row
          label="Disable the registry"
          help="Stops the registry and the mirror. Data volumes are kept."
        >
          <button
            id="registry-disable"
            type="button"
            phx-click="disable_registry"
            class="hl-btn hl-btn-danger"
          >
            Disable
          </button>
        </.setting_row>
      </.settings_group>
    </div>
    """
  end

  # A row whose help is what the operator runs: the commands sit under the label, and the
  # control column stays empty.
  attr :id, :string, required: true
  attr :label, :string, required: true
  slot :inner_block, required: true

  defp instruction_row(assigns) do
    ~H"""
    <div id={@id} class="hl-setting">
      <div>
        <div class="hl-setting-label">{@label}</div>
        <div class="hl-setting-help">{render_slot(@inner_block)}</div>
      </div>
      <div class="hl-setting-control"></div>
    </div>
    """
  end

  # The pill is the container as Docker reports it. Its tone also says whether that is
  # what the operator asked for: a registry that is enabled but not running is a warning.
  defp state_label(:running), do: "Running"
  defp state_label(:stopped), do: "Stopped"
  defp state_label(:absent), do: "Not running"
  defp state_label({:error, _reason}), do: "State unknown"

  defp state_tone(:running, _enabled?), do: "success"
  defp state_tone(:stopped, _enabled?), do: "warning"
  defp state_tone(:absent, true), do: "warning"
  defp state_tone(:absent, false), do: "neutral"
  defp state_tone({:error, _reason}, _enabled?), do: "warning"

  defp state_error({:error, {:connection_error, reason}}), do: "unreachable (#{inspect(reason)})"
  defp state_error({:error, reason}), do: inspect(reason)

  # A switch that posts with the form, so the mirror choice is an unsaved change saved with
  # the rest. The checkbox carries the value; the span beside it is what shows. The hidden
  # input before it posts "false" while the box is unchecked, so the save can tell "off"
  # from "not on screen".
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, required: true
  attr :label, :string, required: true

  defp form_switch(assigns) do
    ~H"""
    <input type="hidden" name={@name} value="false" />
    <label class="inline-flex cursor-pointer has-[:focus-visible]:outline-2">
      <input
        type="checkbox"
        id={@id}
        name={@name}
        value="true"
        role="switch"
        checked={@checked}
        aria-label={@label}
        class="sr-only"
      />
      <span class="hl-switch" aria-checked={to_string(@checked)} aria-hidden="true"></span>
    </label>
    """
  end
end
