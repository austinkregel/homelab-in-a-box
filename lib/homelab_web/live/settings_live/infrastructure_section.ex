defmodule HomelabWeb.SettingsLive.InfrastructureSection do
  @moduledoc """
  The Infrastructure section of Settings: the Docker connection, the cluster panel for
  the selected orchestrator (Swarm levers, or read-only Docker Engine daemon facts), the
  apps still to move onto a network of their own (`AppNetworks`), the addresses of the
  networks HIAB makes (`NetworkAddresses`), the orchestrator and reverse-proxy choices, the
  storage roots, and the orphan sweep with the orphans it is tracking.

  The addresses, the storage roots and the Swarm levers are fields of `#settings-form`,
  saved from the save bar. The orchestrator, reverse-proxy and sweep-mode choices save on
  click.
  """
  use HomelabWeb, :html

  alias Homelab.Infrastructure.DaemonFacts
  alias HomelabWeb.SettingsLive.{AppNetworks, NetworkAddresses}

  attr :docker_socket_path, :string, required: true
  attr :docker_version_info, :any, required: true, doc: "`{:ok, body}` or `{:error, reason}`"
  attr :orchestrators, :list, required: true

  attr :selected_orchestrator, :string,
    required: true,
    doc: "nil when `orchestrator_error` is set"

  attr :orchestrator_error, :any,
    required: true,
    doc: "`Config.fetch_orchestrator/0`'s error reason, or nil"

  attr :gateways, :list, required: true
  attr :selected_gateway, :string, required: true
  attr :adoption_root, :string, required: true
  attr :managed_root, :string, required: true
  attr :swarm_mode?, :boolean, required: true
  attr :swarm_fields, :list, required: true
  attr :swarm_errors, :map, required: true

  attr :swarm_state, :any,
    doc: "`SwarmSettings.load/0`'s result; only loaded, and only read, when `swarm_mode?`"

  attr :swarm_values, :map, doc: "only loaded, and only read, when `swarm_mode?`"

  attr :daemon_facts, :any,
    doc: "`DaemonFacts.load/0`'s result; only loaded, and only read, without `swarm_mode?`"

  attr :route_move, :any, required: true, doc: "`RouteMove.status/0`'s result"
  attr :network_range, :string, required: true, doc: "`NetworkRange.get/0`, or what was typed"
  attr :network_range_refusal, :any, required: true, doc: "`NetworkRange.refusal/0`'s result"

  attr :network_range_untrusted, :any,
    doc: "`NetworkRange.untrusted/0`'s result; only loaded, and only read, without `swarm_mode?`"

  attr :sweep_mode, :string, required: true
  attr :orphans, :list, required: true

  def section(assigns) do
    ~H"""
    <div class="hl-settings">
      <.form
        for={%{}}
        id="settings-form"
        phx-change="settings_change"
        phx-submit="save_settings"
        class="hl-settings"
      >
        <.settings_group id="infra-docker-connection" title="Docker connection">
          <.setting_row id="infra-socket-path" label="Socket path">
            <input
              type="text"
              value={@docker_socket_path}
              readonly
              aria-label="Socket path"
              class="hl-input hl-mono"
            />
          </.setting_row>
          <%= case @docker_version_info do %>
            <% {:ok, info} -> %>
              <.setting_row id="infra-connection" label="Connection">
                <.pill id="infra-connection-state" tone="success">Connected</.pill>
                <:note>{docker_version_note(info)}</:note>
              </.setting_row>
            <% {:error, reason} -> %>
              <.setting_row id="infra-connection" label="Connection">
                <.pill id="infra-connection-state" tone="error">Disconnected</.pill>
                <:note><span class="hl-mono break-all">{inspect(reason)}</span></:note>
              </.setting_row>
          <% end %>
        </.settings_group>

        <AppNetworks.group route_move={@route_move} />
        <NetworkAddresses.group
          :if={not @swarm_mode?}
          range={@network_range}
          refusal={@network_range_refusal}
          untrusted={@network_range_untrusted}
        />

        {if @swarm_mode?, do: render_swarm_cluster(assigns), else: render_engine_daemon(assigns)}

        <.settings_group id="infra-orchestration" title="Orchestration">
          {render_orchestrator_error(assigns)}
          <.setting_row
            id="infra-orchestrator"
            label="Container orchestrator"
            help={choice_help(@orchestrators)}
          >
            <.choices id="orchestrator-choices" label="Container orchestrator">
              <:option
                :for={mod <- @orchestrators}
                id={"orchestrator-#{mod.driver_id()}"}
                selected={@selected_orchestrator == mod.driver_id()}
                phx-click="save_orchestrator"
                phx-value-driver={mod.driver_id()}
              >
                {mod.display_name()}
              </:option>
            </.choices>
          </.setting_row>
          <.setting_row
            id="infra-gateway"
            label="Reverse proxy"
            help={
              "Routes traffic to deployed apps by domain on ports 80 and 443. " <>
                choice_help(@gateways)
            }
          >
            <.choices id="gateway-choices" label="Reverse proxy">
              <:option
                :for={mod <- @gateways}
                id={"gateway-#{mod.driver_id()}"}
                selected={@selected_gateway == mod.driver_id()}
                phx-click="save_gateway"
                phx-value-driver={mod.driver_id()}
              >
                {mod.display_name()}
              </:option>
            </.choices>
          </.setting_row>
        </.settings_group>

        <.settings_group
          id="storage-roots"
          title="Storage roots"
          description="Where migration reads from and writes to. Set them to match the host's disk layout before importing an existing stack."
        >
          <.setting_row
            id="infra-adoption-root"
            label="Adoption root"
            help="Only bind mounts under this path can be imported. A value saved here wins over HOMELAB_ADOPTION_ROOT."
          >
            <input
              type="text"
              id="storage-adoption-root"
              name="storage[adoption_root]"
              value={@adoption_root}
              placeholder="/home/you/homelab"
              aria-label="Adoption root"
              class="hl-input hl-mono"
            />
          </.setting_row>
          <.setting_row
            id="infra-managed-root"
            label="Managed root"
            help="Local disk with headroom, not a network mount. A value saved here wins over HOMELAB_MANAGED_ROOT."
          >
            <input
              type="text"
              id="storage-managed-root"
              name="storage[managed_root]"
              value={@managed_root}
              placeholder="/home/you/homelab-managed"
              aria-label="Managed root"
              class="hl-input hl-mono"
            />
          </.setting_row>
        </.settings_group>
      </.form>

      <.settings_group id="infra-danger" title="Danger" danger>
        <.setting_row
          id="infra-sweep-mode"
          label="Orphan sweep"
          help="An orphan is a managed container with no deployment record. Sever only removes its public route and lists it below, never deleting it. Armed deletes it after the grace period; use it only when you trust every managed label. Paused does nothing, so severed routes are not re-enforced."
        >
          <.choices id="sweep-mode-choices" label="Orphan sweep">
            <:option
              id="sweep-mode-sever_only"
              selected={@sweep_mode == "sever_only"}
              phx-click="save_sweep_mode"
              phx-value-mode="sever_only"
            >
              Sever only
            </:option>
            <:option
              id="sweep-mode-armed"
              selected={@sweep_mode == "armed"}
              phx-click="save_sweep_mode"
              phx-value-mode="armed"
              data-confirm="Arm the orphan sweep? Managed containers without a deployment record will be PERMANENTLY REMOVED after the grace period."
            >
              Armed
            </:option>
            <:option
              id="sweep-mode-paused"
              selected={@sweep_mode == "paused"}
              phx-click="save_sweep_mode"
              phx-value-mode="paused"
            >
              Paused
            </:option>
          </.choices>
        </.setting_row>

        <.table_well :if={@orphans != []} id="orphans" rows={@orphans} row_id={&"orphan-#{&1.id}"}>
          <:col :let={orphan} label="Name" mono>{orphan.name}</:col>
          <:col :let={orphan} label="Container" mono>{String.slice(orphan.id, 0, 12)}</:col>
          <:col :let={orphan} label="Space / App">
            {orphan.tenant || "—"} / {orphan.app || "—"}
          </:col>
          <:col :let={orphan} label="Detected">
            {Calendar.strftime(orphan.detected_at, "%Y-%m-%d %H:%M")}
          </:col>
          <:action :let={orphan}>
            <button
              type="button"
              id={"remove-orphan-#{orphan.id}"}
              phx-click="remove_orphan"
              phx-value-id={orphan.id}
              data-confirm={"Permanently remove container #{orphan.name}? This cannot be undone."}
              class="hl-btn hl-btn-sm hl-btn-danger"
            >
              Remove now
            </button>
          </:action>
        </.table_well>
      </.settings_group>
    </div>
    """
  end

  defp render_orchestrator_error(%{orchestrator_error: nil} = assigns), do: ~H""

  defp render_orchestrator_error(
         %{orchestrator_error: {:unknown_orchestrator, _id, _valid} = reason} = assigns
       ) do
    assigns = assign(assigns, :detail, Homelab.Config.describe_orchestrator_error(reason))

    ~H"""
    <.notice
      id="infra-orchestrator-error"
      tone="error"
      title="The recorded orchestrator names no driver."
    >
      Choose the orchestrator this host runs.
      <:details>{@detail}</:details>
    </.notice>
    """
  end

  defp render_orchestrator_error(assigns) do
    ~H"""
    <.notice
      id="infra-orchestrator-error"
      tone="error"
      title="Could not tell which orchestrator this host runs."
    >
      No orchestrator is recorded, and the Docker daemon did not say whether this host is a Swarm manager. Choose the orchestrator it runs.
      <:details>{inspect(@orchestrator_error)}</:details>
    </.notice>
    """
  end

  defp render_swarm_cluster(assigns) do
    ~H"""
    <.settings_group
      id="infra-swarm"
      title="Swarm cluster"
      description="Applies to every node and every service, not to one deployment. Stored by Swarm itself, not by this app."
    >
      <%= case @swarm_state do %>
        <% {:ok, state} -> %>
          <.fact id="swarm-nodes" label="Nodes">{state.facts.nodes || "—"}</.fact>
          <.fact id="swarm-managers" label="Managers">{state.facts.managers || "—"}</.fact>
          <.fact id="swarm-workers" label="Workers">{worker_count(state.facts)}</.fact>
          <.fact id="swarm-this-node" label="This node">
            {if state.facts.is_manager, do: "Manager", else: "Worker"}
          </.fact>
          <.fact id="swarm-docker-version" label="Docker version">
            {state.facts.server_version || "—"}
          </.fact>
          <.fact id="swarm-name" label="Cluster name">{state.facts.name || "—"}</.fact>
          <.fact id="swarm-created" label="Created">
            {format_timestamp(state.facts.created_at)}
          </.fact>
          <.fact id="swarm-updated" label="Last changed">
            {format_timestamp(state.facts.updated_at)}
          </.fact>
          <.fact id="swarm-version-index" label="Spec version" mono>
            {state.facts.version_index || "—"}
          </.fact>
          <.fact id="swarm-id" label="Swarm ID" mono>{state.facts.swarm_id || "—"}</.fact>
          <div :if={state.facts.root_rotation_in_progress} class="border-t border-line px-6 py-4">
            <.notice
              id="swarm-root-rotation"
              tone="warning"
              title="A root CA rotation is in progress."
            >
              Wait for it to finish before changing certificate settings.
            </.notice>
          </div>
        <% {:error, :not_in_swarm} -> %>
          <div class="px-6 py-4">
            <.notice id="swarm-not-in-swarm" tone="warning" title="This node is not in a swarm.">
              Docker Swarm is selected as the orchestrator, but the daemon has not joined a
              swarm, so there are no cluster settings to show. Run
              <code class="hl-mono">docker swarm init</code>
              on this host, or switch the orchestrator below to Docker Engine.
            </.notice>
          </div>
        <% {:error, :not_a_manager} -> %>
          <div class="px-6 py-4">
            <.notice id="swarm-not-a-manager" tone="warning" title="This node is a worker.">
              Only manager nodes can read or change cluster settings. Open this page on a
              manager, or promote this node.
            </.notice>
          </div>
        <% {:error, reason} -> %>
          <div class="px-6 py-4">
            <.notice id="swarm-error" tone="error" title="Could not read the cluster.">
              {swarm_error_message(reason)}
            </.notice>
          </div>
      <% end %>
    </.settings_group>

    <%= case @swarm_state do %>
      <% {:ok, state} -> %>
        <.settings_group
          id="swarm-settings"
          title="Cluster settings"
          description="Each has a sane default, takes effect without restarting anything, and can be set back."
        >
          <.setting_row
            :for={field <- @swarm_fields}
            id={"swarm-field-#{field.param}"}
            label={field.label}
            help={"#{field.what} #{field.tradeoff}"}
          >
            <div class="hl-row">
              <input
                type="number"
                id={"swarm-#{field.param}"}
                name={"swarm[#{field.param}]"}
                value={Map.get(@swarm_values, field.param)}
                min={field.min}
                max={field.max}
                step="1"
                aria-label={field.label}
                aria-invalid={Map.has_key?(@swarm_errors, field.key) && "true"}
                class="hl-input"
              />
              <span class="hl-subtle whitespace-nowrap">{field.unit}</span>
            </div>
            <:note>Docker's default: {field.default}</:note>
            <:note :if={Map.has_key?(@swarm_errors, field.key)}>
              <span id={"swarm-#{field.param}-error"} class="hl-ink-error">
                {Map.get(@swarm_errors, field.key)}
              </span>
            </:note>
          </.setting_row>
        </.settings_group>

        <.settings_group
          id="swarm-locked"
          title="Not editable here"
          description="Shown so you know what they are set to. A wrong value can take the cluster down in a way a web form cannot undo, so they are read only."
        >
          <.setting_row
            :for={{locked, index} <- Enum.with_index(state.locked)}
            id={"swarm-locked-#{index}"}
            label={locked.label}
            help={locked.why}
          >
            <span class="hl-mono">{locked.value}</span>
          </.setting_row>
        </.settings_group>
      <% _not_loaded -> %>
    <% end %>
    """
  end

  defp render_engine_daemon(assigns) do
    ~H"""
    <.settings_group
      id="infra-daemon"
      title="Docker Engine daemon"
      description="Read only. Set in /etc/docker/daemon.json on the host; applied when the daemon restarts."
    >
      <%= case @daemon_facts do %>
        <% {:ok, facts} -> %>
          <.fact id="daemon-version" label="Version">{facts.server_version || "—"}</.fact>
          <.fact id="daemon-storage-driver" label="Storage driver" mono>
            {facts.storage_driver || "—"}
          </.fact>
          <.fact id="daemon-logging-driver" label="Logging driver" mono>
            {facts.logging_driver || "—"}
          </.fact>
          <.fact id="daemon-cgroup-driver" label="Cgroup driver" mono>
            {facts.cgroup_driver || "—"} (v{facts.cgroup_version || "?"})
          </.fact>
          <.fact id="daemon-cpus" label="CPUs">{facts.cpus || "—"}</.fact>
          <.fact id="daemon-memory" label="Total memory">
            {DaemonFacts.format_memory(facts.memory_bytes)}
          </.fact>
          <.fact id="daemon-containers" label="Containers">
            {facts.containers_running || 0} running / {facts.containers || 0} total
          </.fact>
          <.fact id="daemon-images" label="Images">{facts.images || 0}</.fact>
          <.fact id="daemon-os" label="Operating system">{facts.operating_system || "—"}</.fact>
          <.fact id="daemon-root-dir" label="Docker root directory" mono>
            {facts.docker_root_dir || "—"}
          </.fact>

          <div id="daemon-live-restore" class="hl-setting">
            <div>
              <div class="hl-setting-label">Live restore</div>
              <div :if={facts.live_restore} class="hl-setting-help">
                Containers keep running when the Docker daemon restarts, so an upgrade or a
                daemon crash does not take your services down with it.
              </div>
              <div :if={!facts.live_restore} class="hl-setting-help">
                Every container stops when the Docker daemon restarts, including for an apt
                upgrade of Docker. Add <span class="hl-mono">{"{\"live-restore\": true}"}</span>
                to /etc/docker/daemon.json and restart the daemon once. The Docker API cannot
                set it.
              </div>
            </div>
            <div class="hl-setting-control">
              <.pill
                id="daemon-live-restore-state"
                tone={if facts.live_restore, do: "success", else: "warning"}
              >
                {if facts.live_restore, do: "On", else: "Off"}
              </.pill>
            </div>
          </div>

          <div :if={facts.warnings != []} id="daemon-warnings" class="hl-setting">
            <div>
              <div class="hl-setting-label">Daemon warnings</div>
              <div class="hl-setting-help">
                Reported by Docker itself, usually about kernel features it wanted and did not
                find.
              </div>
              <ul class="mt-2 space-y-1">
                <li :for={warning <- facts.warnings} class="hl-mono text-ink-muted">{warning}</li>
              </ul>
            </div>
            <div class="hl-setting-control">
              <.pill id="daemon-warnings-count" tone="warning">
                {length(facts.warnings)} {if length(facts.warnings) == 1,
                  do: "warning",
                  else: "warnings"}
              </.pill>
            </div>
          </div>
        <% {:error, reason} -> %>
          <div class="px-6 py-4">
            <.notice id="daemon-error" tone="error" title="Could not read the daemon.">
              {swarm_error_message(reason)}
            </.notice>
          </div>
      <% end %>
    </.settings_group>
    """
  end

  # A read-only fact in a settings row: the label on the left, the value where a control
  # would be.
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :mono, :boolean, default: false
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <.setting_row id={@id} label={@label}>
      <span class={["text-right break-all", @mono && "hl-mono"]}>{render_slot(@inner_block)}</span>
    </.setting_row>
    """
  end

  # One choice of several that saves on click: a row of buttons, the selected one filled.
  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "accessible name of the group"

  slot :option,
    required: true,
    validate_attrs: false,
    doc: "one choice; takes `selected` (boolean) and any other button attribute"

  defp choices(assigns) do
    ~H"""
    <div id={@id} class="hl-row" role="group" aria-label={@label}>
      <button
        :for={option <- @option}
        type="button"
        aria-pressed={to_string(option[:selected] == true)}
        class={["hl-btn hl-btn-sm hl-btn-secondary", option[:selected] && "hl-primary"]}
        {assigns_to_attributes(option, [:selected])}
      >
        {render_slot(option)}
      </button>
    </div>
    """
  end

  # Each driver's name and what it does, so the help covers every option the row offers.
  defp choice_help(drivers),
    do: Enum.map_join(drivers, " ", &"#{&1.display_name()}: #{&1.description()}.")

  defp docker_version_note(info) do
    case info["Version"] || info["ApiVersion"] do
      nil -> "Docker did not report a version"
      version -> "Docker #{version}"
    end
  end

  defp worker_count(%{nodes: nodes, managers: managers})
       when is_integer(nodes) and is_integer(managers),
       do: nodes - managers

  defp worker_count(_), do: "—"

  # Docker timestamps are RFC3339 with nanosecond precision, which DateTime.from_iso8601/1
  # parses fine but nobody wants to read. Show the minute and drop the rest.
  defp format_timestamp(nil), do: "—"

  defp format_timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%Y-%m-%d %H:%M")
      _ -> value
    end
  end

  defp format_timestamp(_), do: "—"

  @doc """
  A sentence for a failed read or update of the swarm or daemon. Public because
  `HomelabWeb.SettingsLive` words the flash for a refused swarm save with it.
  """
  def swarm_error_message({:docker_unavailable, reason}),
    do: "The Docker daemon could not be reached (#{inspect(reason)})."

  def swarm_error_message(:not_in_swarm), do: "This node is not part of a swarm."
  def swarm_error_message(:not_a_manager), do: "This node is not a swarm manager."

  def swarm_error_message(:missing_swarm_version),
    do: "Docker did not report a spec version, so the change could not be applied safely."

  def swarm_error_message({:http_error, status, body}),
    do: "Docker rejected the change (HTTP #{status}): #{docker_message(body)}"

  def swarm_error_message({:connection_error, reason}),
    do: "The Docker daemon could not be reached (#{inspect(reason)})."

  def swarm_error_message(other), do: inspect(other)

  defp docker_message(%{"message" => message}) when is_binary(message), do: message
  defp docker_message(body) when is_binary(body), do: body
  defp docker_message(body), do: inspect(body)
end
