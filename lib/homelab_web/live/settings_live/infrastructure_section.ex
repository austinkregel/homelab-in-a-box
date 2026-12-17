defmodule HomelabWeb.SettingsLive.InfrastructureSection do
  @moduledoc """
  The Infrastructure section of Settings: the Docker connection, the cluster panel for
  the selected orchestrator (Swarm levers, or read-only Docker Engine daemon facts), the
  orchestrator and reverse-proxy choices, the storage roots, and the orphan sweep with the
  orphans it is tracking.
  """
  use HomelabWeb, :html

  alias Homelab.Infrastructure.DaemonFacts

  attr :docker_socket_path, :string, required: true
  attr :docker_version_info, :any, required: true, doc: "`{:ok, body}` or `{:error, reason}`"
  attr :orchestrators, :list, required: true
  attr :selected_orchestrator, :string, required: true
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

  attr :sweep_mode, :string, required: true
  attr :orphans, :list, required: true

  def section(assigns) do
    ~H"""
    <div class="p-4 space-y-5">
      <.form
        for={%{}}
        id="settings-form"
        phx-change="settings_change"
        phx-submit="save_settings"
        class="space-y-5"
      >
        <div>
          <h2 class="text-lg font-semibold text-base-content mb-4">Docker Connection</h2>
          <div class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Socket Path</label>
              <input
                type="text"
                value={@docker_socket_path}
                readonly
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content/70 py-2.5 px-3 font-mono"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Connection Status
              </label>
              <%= case @docker_version_info do %>
                <% {:ok, info} -> %>
                  <div class="rounded-lg border border-success/20 bg-success/5 p-4">
                    <div class="flex items-center gap-2 text-success font-medium mb-2">
                      <.icon name="hero-check-circle" class="size-5" />
                      <span>Connected</span>
                    </div>
                    <p class="text-sm text-base-content/70">
                      Version: {info["Version"] || info["ApiVersion"] || "—"}
                    </p>
                  </div>
                <% {:error, reason} -> %>
                  <div class="rounded-lg border border-error/20 bg-error/5 p-4">
                    <div class="flex items-center gap-2 text-error font-medium">
                      <.icon name="hero-x-mark" class="size-5" />
                      <span>Disconnected</span>
                    </div>
                    <p class="text-sm text-base-content/70 mt-1">{inspect(reason)}</p>
                  </div>
              <% end %>
            </div>
          </div>
        </div>

        <hr class="border-base-content/[0.06]" />

        {if @swarm_mode?, do: render_swarm_cluster(assigns), else: render_engine_daemon(assigns)}

        <hr class="border-base-content/[0.06]" />

        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">Container Orchestrator</h2>
          <p class="text-sm text-base-content/50 mb-4">
            Controls how containers are managed and deployed.
          </p>
          <div class="space-y-2 max-w-md">
            <button
              :for={mod <- @orchestrators}
              type="button"
              phx-click="save_orchestrator"
              phx-value-driver={mod.driver_id()}
              class={[
                "w-full text-left rounded-lg border p-4 transition-all cursor-pointer",
                if(@selected_orchestrator == mod.driver_id(),
                  do: "border-primary bg-primary/5 ring-1 ring-primary/20",
                  else: "border-base-content/10 hover:border-base-content/20 bg-base-100"
                )
              ]}
            >
              <div class="flex items-center gap-3">
                <div class={[
                  "w-4 h-4 rounded-full border-2 flex items-center justify-center shrink-0",
                  if(@selected_orchestrator == mod.driver_id(),
                    do: "border-primary",
                    else: "border-base-content/20"
                  )
                ]}>
                  <div
                    :if={@selected_orchestrator == mod.driver_id()}
                    class="w-2 h-2 rounded-full bg-primary"
                  >
                  </div>
                </div>
                <div>
                  <p class="text-sm font-medium text-base-content">{mod.display_name()}</p>
                  <p class="text-xs text-base-content/50 mt-0.5">{mod.description()}</p>
                </div>
              </div>
            </button>
          </div>
        </div>

        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">Reverse Proxy</h2>
          <p class="text-sm text-base-content/50 mb-4">
            Routes traffic to deployed apps via their domains on ports 80/443.
          </p>
          <div class="space-y-2 max-w-md">
            <button
              :for={mod <- @gateways}
              type="button"
              phx-click="save_gateway"
              phx-value-driver={mod.driver_id()}
              class={[
                "w-full text-left rounded-lg border p-4 transition-all cursor-pointer",
                if(@selected_gateway == mod.driver_id(),
                  do: "border-primary bg-primary/5 ring-1 ring-primary/20",
                  else: "border-base-content/10 hover:border-base-content/20 bg-base-100"
                )
              ]}
            >
              <div class="flex items-center gap-3">
                <div class={[
                  "w-4 h-4 rounded-full border-2 flex items-center justify-center shrink-0",
                  if(@selected_gateway == mod.driver_id(),
                    do: "border-primary",
                    else: "border-base-content/20"
                  )
                ]}>
                  <div
                    :if={@selected_gateway == mod.driver_id()}
                    class="w-2 h-2 rounded-full bg-primary"
                  >
                  </div>
                </div>
                <div>
                  <p class="text-sm font-medium text-base-content">{mod.display_name()}</p>
                  <p class="text-xs text-base-content/50 mt-0.5">{mod.description()}</p>
                </div>
              </div>
            </button>
          </div>
        </div>

        <div>
          <h2 class="text-lg font-semibold text-base-content mb-2">Storage roots</h2>
          <p class="text-sm text-base-content/50 mb-4">
            Where migration reads from and writes to. Set these to match your host's disk layout
            <em>before</em>
            importing an existing stack. (Also settable via the <code>HOMELAB_ADOPTION_ROOT</code>
            / <code>HOMELAB_MANAGED_ROOT</code>
            env vars; a value saved here wins.)
          </p>
          <div id="storage-roots" class="space-y-4 max-w-md">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Adoption root
              </label>
              <input
                type="text"
                name="storage[adoption_root]"
                value={@adoption_root}
                placeholder="/home/you/homelab"
                class="w-full rounded-lg border border-base-content/15 bg-base-100 px-3 py-2 text-sm font-mono"
              />
              <p class="text-xs text-base-content/40 mt-1">
                Only bind mounts under this path are discoverable for import.
              </p>
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                Managed root
              </label>
              <input
                type="text"
                name="storage[managed_root]"
                value={@managed_root}
                placeholder="/home/you/homelab-managed"
                class="w-full rounded-lg border border-base-content/15 bg-base-100 px-3 py-2 text-sm font-mono"
              />
              <p class="text-xs text-base-content/40 mt-1">
                Local disk (with headroom) where plane-managed volumes physically live. Not a network mount.
              </p>
            </div>
          </div>
        </div>
      </.form>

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
    </div>
    """
  end

  defp render_swarm_cluster(assigns) do
    ~H"""
    <div>
      <h2 class="text-lg font-semibold text-base-content mb-2">Swarm cluster</h2>
      <p class="text-sm text-base-content/50 mb-4">
        Settings that apply to the whole cluster — every node and every service — rather than to
        one deployment. They are stored by Swarm itself, not by this app.
      </p>

      <%= case @swarm_state do %>
        <% {:ok, state} -> %>
          <div class="space-y-5">
            <%!-- What the cluster actually is right now --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4">
              <h3 class="text-sm font-semibold text-base-content mb-3">Cluster facts</h3>
              <dl class="grid grid-cols-2 sm:grid-cols-3 gap-x-4 gap-y-3 text-xs">
                <div>
                  <dt class="text-base-content/50">Nodes</dt>
                  <dd class="font-medium text-base-content">{state.facts.nodes || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Managers</dt>
                  <dd class="font-medium text-base-content">{state.facts.managers || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Workers</dt>
                  <dd class="font-medium text-base-content">
                    {worker_count(state.facts)}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">This node</dt>
                  <dd class="font-medium text-base-content">
                    {if state.facts.is_manager, do: "Manager", else: "Worker"}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Docker version</dt>
                  <dd class="font-medium text-base-content">
                    {state.facts.server_version || "—"}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Cluster name</dt>
                  <dd class="font-medium text-base-content">{state.facts.name || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Created</dt>
                  <dd class="font-medium text-base-content">
                    {format_timestamp(state.facts.created_at)}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Last changed</dt>
                  <dd class="font-medium text-base-content">
                    {format_timestamp(state.facts.updated_at)}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Spec version</dt>
                  <dd class="font-medium text-base-content font-mono">
                    {state.facts.version_index || "—"}
                  </dd>
                </div>
                <div class="col-span-2 sm:col-span-3">
                  <dt class="text-base-content/50">Swarm ID</dt>
                  <dd class="font-mono text-base-content/70 break-all">
                    {state.facts.swarm_id || "—"}
                  </dd>
                </div>
              </dl>
              <p
                :if={state.facts.root_rotation_in_progress}
                class="mt-3 text-xs text-warning"
              >
                A root CA rotation is in progress. Wait for it to finish before changing
                certificate settings.
              </p>
            </div>

            <%!-- The safe levers --%>
            <div class="rounded-lg border border-base-content/[0.06] p-4">
              <h3 class="text-sm font-semibold text-base-content mb-1">Safe to change</h3>
              <p class="text-xs text-base-content/50 mb-4">
                Each of these has a sane default, takes effect without restarting anything, and can
                be set back if you don't like it.
              </p>
              <div id="swarm-settings">
                <div class="space-y-5">
                  <div :for={field <- @swarm_fields}>
                    <label class="block text-sm font-medium text-base-content/80 mb-1">
                      {field.label}
                    </label>
                    <p class="text-xs text-base-content/60 mb-1">{field.what}</p>
                    <p class="text-xs text-base-content/40 mb-2">{field.tradeoff}</p>
                    <div class="flex items-center gap-2 max-w-xs">
                      <input
                        type="number"
                        name={"swarm[#{field.param}]"}
                        value={Map.get(@swarm_values, field.param)}
                        min={field.min}
                        max={field.max}
                        step="1"
                        class={[
                          "w-32 rounded-lg bg-base-200 border-0 text-sm text-base-content py-2 px-3 focus:ring-2 focus:ring-primary/50",
                          Map.has_key?(@swarm_errors, field.key) && "ring-2 ring-error"
                        ]}
                      />
                      <span class="text-xs text-base-content/50">{field.unit}</span>
                    </div>
                    <p class="text-xs text-base-content/40 mt-1">
                      Docker's default: {field.default}
                    </p>
                    <p
                      :if={Map.has_key?(@swarm_errors, field.key)}
                      class="text-xs text-error mt-1"
                    >
                      {Map.get(@swarm_errors, field.key)}
                    </p>
                  </div>
                </div>
              </div>
            </div>

            <%!-- The levers we refuse to hand over, and why --%>
            <div class="rounded-lg border border-warning/20 bg-warning/5 p-4">
              <h3 class="text-sm font-semibold text-base-content mb-1">
                Not editable here — and why
              </h3>
              <p class="text-xs text-base-content/60 mb-4">
                These exist, and they are shown so you know what they are set to. Getting any of
                them wrong can take the cluster down in a way a web form cannot help you undo, so
                they are read-only on purpose.
              </p>
              <div class="space-y-3">
                <div :for={locked <- state.locked} class="text-xs">
                  <div class="flex items-baseline justify-between gap-3">
                    <span class="font-semibold text-base-content">{locked.label}</span>
                    <span class="font-mono text-base-content/70 shrink-0">{locked.value}</span>
                  </div>
                  <p class="text-base-content/50 mt-0.5">{locked.why}</p>
                </div>
              </div>
            </div>
          </div>
        <% {:error, :not_in_swarm} -> %>
          <div class="rounded-lg border border-warning/20 bg-warning/5 p-4 text-sm">
            <p class="font-medium text-base-content mb-1">This node is not in a swarm.</p>
            <p class="text-xs text-base-content/60">
              Docker Swarm is selected as the orchestrator, but the daemon has not joined a swarm,
              so there are no cluster settings to show. Run <code>docker swarm init</code>
              on this host, or switch the orchestrator below to Docker Engine.
            </p>
          </div>
        <% {:error, :not_a_manager} -> %>
          <div class="rounded-lg border border-warning/20 bg-warning/5 p-4 text-sm">
            <p class="font-medium text-base-content mb-1">This node is a worker.</p>
            <p class="text-xs text-base-content/60">
              Only manager nodes can read or change cluster settings. Open this page on a manager,
              or promote this node.
            </p>
          </div>
        <% {:error, reason} -> %>
          <div class="rounded-lg border border-error/20 bg-error/5 p-4 text-sm">
            <p class="font-medium text-base-content mb-1">Could not read the cluster.</p>
            <p class="text-xs text-base-content/60">{swarm_error_message(reason)}</p>
          </div>
      <% end %>
    </div>
    """
  end

  defp render_engine_daemon(assigns) do
    ~H"""
    <div>
      <h2 class="text-lg font-semibold text-base-content mb-2">Docker Engine daemon</h2>
      <p class="text-sm text-base-content/50 mb-4">
        Standalone Docker Engine, so there is no cluster to configure. The daemon's own settings
        are not changeable over the Docker API at all — they live in
        <code>/etc/docker/daemon.json</code>
        on the host and only take effect when the daemon restarts. Everything below is read-only
        for that reason; there is nothing here we could honestly offer you a form for.
      </p>

      <%= case @daemon_facts do %>
        <% {:ok, facts} -> %>
          <div class="space-y-5">
            <div class="rounded-lg border border-base-content/[0.06] p-4">
              <h3 class="text-sm font-semibold text-base-content mb-3">Daemon facts</h3>
              <dl class="grid grid-cols-2 sm:grid-cols-3 gap-x-4 gap-y-3 text-xs">
                <div>
                  <dt class="text-base-content/50">Version</dt>
                  <dd class="font-medium text-base-content">{facts.server_version || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Storage driver</dt>
                  <dd class="font-medium text-base-content font-mono">
                    {facts.storage_driver || "—"}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Logging driver</dt>
                  <dd class="font-medium text-base-content font-mono">
                    {facts.logging_driver || "—"}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Cgroup driver</dt>
                  <dd class="font-medium text-base-content font-mono">
                    {facts.cgroup_driver || "—"} (v{facts.cgroup_version || "?"})
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">CPUs</dt>
                  <dd class="font-medium text-base-content">{facts.cpus || "—"}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Total memory</dt>
                  <dd class="font-medium text-base-content">
                    {DaemonFacts.format_memory(facts.memory_bytes)}
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Containers</dt>
                  <dd class="font-medium text-base-content">
                    {facts.containers_running || 0} running / {facts.containers || 0} total
                  </dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Images</dt>
                  <dd class="font-medium text-base-content">{facts.images || 0}</dd>
                </div>
                <div>
                  <dt class="text-base-content/50">Operating system</dt>
                  <dd class="font-medium text-base-content">{facts.operating_system || "—"}</dd>
                </div>
                <div class="col-span-2 sm:col-span-3">
                  <dt class="text-base-content/50">Docker root directory</dt>
                  <dd class="font-mono text-base-content/70 break-all">
                    {facts.docker_root_dir || "—"}
                  </dd>
                </div>
              </dl>
            </div>

            <div class={[
              "rounded-lg border p-4 text-xs",
              if(facts.live_restore,
                do: "border-success/20 bg-success/5",
                else: "border-warning/20 bg-warning/5"
              )
            ]}>
              <p class="text-sm font-semibold text-base-content mb-1">
                Live restore: {if facts.live_restore, do: "on", else: "off"}
              </p>
              <p :if={facts.live_restore} class="text-base-content/60">
                Containers keep running when the Docker daemon restarts — an upgrade or a daemon
                crash will not take your services down with it.
              </p>
              <p :if={!facts.live_restore} class="text-base-content/60">
                Every container on this host stops when the Docker daemon restarts, including for a
                routine <code>apt upgrade</code>
                of Docker itself. Turn it on by adding <code>{"{\"live-restore\": true}"}</code>
                to <code>/etc/docker/daemon.json</code>
                and restarting the daemon once. (Not settable from here — the API has no endpoint
                for it.)
              </p>
            </div>

            <div
              :if={facts.warnings != []}
              class="rounded-lg border border-warning/20 bg-warning/5 p-4"
            >
              <h3 class="text-sm font-semibold text-base-content mb-2">Daemon warnings</h3>
              <p class="text-xs text-base-content/50 mb-2">
                Reported by Docker itself. Usually about kernel features it wanted and did not find.
              </p>
              <ul class="list-disc list-inside space-y-1">
                <li :for={warning <- facts.warnings} class="text-xs text-base-content/70">
                  {warning}
                </li>
              </ul>
            </div>
          </div>
        <% {:error, reason} -> %>
          <div class="rounded-lg border border-error/20 bg-error/5 p-4 text-sm">
            <p class="font-medium text-base-content mb-1">Could not read the daemon.</p>
            <p class="text-xs text-base-content/60">{swarm_error_message(reason)}</p>
          </div>
      <% end %>
    </div>
    """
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
