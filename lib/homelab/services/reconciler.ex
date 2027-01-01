defmodule Homelab.Services.Reconciler do
  @moduledoc """
  Continuous control loop that makes deployment state fail-closed and self-healing.

  Every tick (and on every Docker event-stream reconnect) it:

    1. **Converges** each tracked deployment's status to the actual container
       state, using the readiness model (a template-declared healthcheck, else a
       running-and-stable window). This is what un-sticks `:deploying`. On Docker Engine a
       `:failed` or `:stopped` row whose container is up again becomes `:running` too, and a
       container still on the restart policy that used to be the default gets the current one.
    2. **Times out** deploys stuck in `:deploying` that never reached `:running`, and
       marks them `:failed`.
    3. **Enforces the ingress invariant**: a deployment that should have a route is on the
       network Traefik reaches it on, whether it is up or not, and one that should not is
       off it. On Docker Swarm it is on it only while it is `:running`. A netns donor is on
       it for as long as it carries a routed child. A container that would serve an app
       without the SSO or LAN only check its access mode asks for is off it, Traefik answers
       503 for that app's routes (`Homelab.Infrastructure.close_routes/2`), and admins are
       told once. Idempotent. Then moves the next app that is not on a route network of its
       own yet onto one (`Homelab.Deployments.RouteMove`).
    4. **Sweeps orphans**: a managed container with no deployment record. The
       action taken depends on the `reconciler_sweep_mode` setting:
         * `sever_only` (default): sever the public route, notify, and record the
           orphan — but **never** delete the container. The user reviews and
           removes orphans by hand under Settings → Danger Zone.
         * `armed`: sever, then delete the container after a grace period. Arming
           resets every recorded orphan's grace clock, so nothing is deleted on
           the very next tick after switching modes.
         * `paused`: no orphan handling at all (severed routes are not enforced).
       The orphan registry is in-memory GenServer state (no persistence, no
       migration): after a restart the next pass re-discovers and re-severs
       orphans within one interval, and in `armed` mode the grace clock restarts —
       which is strictly safer than deleting sooner.
    5. **Audits external bypasses**: deployments reachable via host ports (not
       Traefik) raise an admin alert.

  Before the third step HIAB joins the networks of the apps its own settings name
  (`Homelab.Infrastructure.DialledApps`): the move takes them off the one it shares with
  them.

  Every containment action alerts admins (activity log + notification). The loop
  never severs a workload container's internal/mesh networks — internal
  reachability is whatever Docker network membership allows; only the public
  (Traefik) path is ever cut here.
  """

  use GenServer
  require Logger

  alias Homelab.Accounts
  alias Homelab.Backups.Hold
  alias Homelab.Deployments
  alias Homelab.Deployments.{Access, Netns, OperatorAction, ReleaseRunner, Releases}
  alias Homelab.Deployments.{RouteMove, RouteMoveFailure, RouteNetwork, SpecBuilder}
  alias Homelab.Docker.Network
  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.DialledApps
  alias Homelab.Notifications
  alias Homelab.Orchestrators.{DockerEngine, DockerSwarm}
  alias Homelab.Services.{ActivityLog, DockerEventListener}
  alias Homelab.Settings

  @pubsub_topic "deployments:status"
  @default_interval_ms 20_000
  @deploying_timeout_ms 120_000
  @orphan_grace_ms 120_000
  # How long a `:pending` row with no release is left alone before it is treated as
  # stranded rather than as a deploy that is still being planned.
  @stranded_grace_ms 120_000
  @stable_ms 10_000
  # An app that goes down again within this long of being reported up again has to stay up
  # longer than it did to be reported up once more. Never longer than this.
  @relapse_ms 600_000
  # Docker starting a container again more often than this, without it staying up in between,
  # is a container that keeps exiting.
  @restarts_tolerated 3
  @sweep_mode_setting "reconciler_sweep_mode"
  # How a release that did not finish settles: rolled back, with a failed rollback, or
  # abandoned by an operator.
  @failed_release_statuses [:rolled_back, :rollback_failed, :failed]

  # The orphans as `list_orphans/0` gives them, here rather than in the process state alone,
  # so a page reads them without waiting for a pass.
  @table :homelab_reconciler
  @remove_timeout_ms 60_000
  @routes_timeout_ms 30_000

  # Traefik reads a file that changed within about two seconds.
  @closed_within_ms 10_000
  @closed_interval_ms 200

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Requests an out-of-band reconcile. Safe to call when not running (no-op)."
  def request_sync do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, :request_sync)
    end
  end

  @doc "Runs a reconcile synchronously and returns when complete. For tests/ops."
  def sync_now(timeout \\ 5_000) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :sync, timeout)
    end
  end

  @doc """
  Opens the closed routes of apps whose container has its check by now, which otherwise
  waits for the next pass. For a release, once its container is up.
  """
  @spec open_guarded_routes() :: :ok
  def open_guarded_routes, do: ask_about_routes(:open_guarded_routes)

  @doc """
  Closes the routes of apps that run without their check, which otherwise waits for the next
  pass. For a release that gave an app its previous container back.
  """
  @spec close_unguarded_routes() :: :ok
  def close_unguarded_routes, do: ask_about_routes({:close_unguarded_routes, MapSet.new()})

  @doc """
  `close_unguarded_routes/0` with the containers `ids`, which are stopped and about to be
  started, or the Swarm services, which are about to go back to their previous spec. Returns
  once Traefik has their routes closed, and after half a minute all the same. They are down
  meanwhile, so what is started together is to be asked about together.
  """
  @spec close_before_start([String.t()]) :: :ok
  def close_before_start(ids) do
    answer_by = System.monotonic_time(:millisecond) + @routes_timeout_ms

    ask_about_routes({:close_unguarded_routes, MapSet.new(ids)}, fn closed ->
      rules = MapSet.new(closed, & &1.rule)
      closed_by = System.monotonic_time(:millisecond) + @closed_within_ms
      await_closed(rules, min(closed_by, answer_by))
    end)
  end

  @doc """
  Says that the containers `ids`, which `close_before_start/1` was told of, have been started
  or will not be.
  """
  @spec done_starting([String.t()]) :: :ok
  def done_starting(ids), do: GenServer.cast(__MODULE__, {:done_starting, ids})

  # Only the reconciler says which routes are closed, one look at a time. It answers after a
  # pass that is running. A release goes on without an answer: the next pass does the same,
  # and its container must not stay down for it.
  defp ask_about_routes(question, then \\ fn _closed -> :ok end) do
    pid = Process.whereis(__MODULE__)

    with true <- pid != nil and pid != self(),
         {:ok, closed} <- GenServer.call(pid, question, @routes_timeout_ms),
         :ok <- then.(closed) do
      :ok
    else
      false -> :ok
      {:error, reason} -> not_told(reason)
    end
  catch
    :exit, reason -> not_told(reason)
  end

  defp not_told(reason) do
    Logger.error("[Reconciler] a release goes on with routes as they are: #{inspect(reason)}")
    :ok
  end

  defp await_closed(rules, deadline) do
    with false <- Enum.empty?(rules),
         {:ok, closed} <- traefik_access().closed_rules(),
         false <- MapSet.subset?(rules, MapSet.new(closed)) do
      if System.monotonic_time(:millisecond) >= deadline do
        {:error, {:not_closed_by_traefik, MapSet.to_list(rules)}}
      else
        Process.sleep(@closed_interval_ms)
        await_closed(rules, deadline)
      end
    else
      true -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp traefik_access,
    do: Application.get_env(:homelab, :traefik_access, Homelab.Infrastructure.TraefikAccess)

  @doc """
  The currently-tracked orphaned containers (managed containers with no
  deployment record). Safe to call when the reconciler isn't running — returns
  `[]` — so LiveViews can render without depending on the GenServer. It does not wait for
  a pass that is running.
  """
  def list_orphans do
    case :ets.lookup(@table, :orphans) do
      [{:orphans, orphans}] -> orphans
      [] -> []
    end
  rescue
    # The table belongs to the reconciler and goes when it does.
    ArgumentError -> []
  end

  @doc """
  Manually removes a tracked orphan container now (the only delete path when the
  sweep is not `armed`). Returns `:ok`, `{:error, :not_orphaned}` for an unknown
  id, or `{:error, reason}` if the orchestrator undeploy fails. Waits for a pass that is
  running, and for the container to stop.
  """
  def remove_orphan(container_id) do
    case Process.whereis(__MODULE__) do
      nil -> {:error, :not_orphaned}
      pid -> GenServer.call(pid, {:remove_orphan, container_id}, @remove_timeout_ms)
    end
  end

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    interval = Keyword.get(opts, :interval, cfg(:interval_ms, @default_interval_ms))

    state = %{
      interval: interval,
      orphans: %{},
      sweep_mode: :sever_only,
      flagged_bypass: MapSet.new(),
      # Deployment id => when it was last reported up again, and after how long a run.
      recoveries: %{},
      # Container => how often Docker had restarted it when it was last reported up again, or
      # first found down.
      settled: %{},
      # Containers known not to be on the restart policy that used to be the default.
      policy_checked: MapSet.new(),
      # The routes Traefik was last told to close, `:unknown` when it may have others.
      closed_routes: :unknown,
      # Containers a release is about to start again (`close_before_start/1`).
      starting: MapSet.new()
    }

    if is_integer(interval), do: schedule_tick(interval)
    {:ok, state, {:continue, :initial_sync}}
  end

  @impl true
  def handle_continue(:initial_sync, state) do
    {:noreply, reconcile(state)}
  end

  @impl true
  def handle_info(:tick, state) do
    state = reconcile(state)
    schedule_tick(state.interval)
    {:noreply, state}
  end

  def handle_info(:sync, state), do: {:noreply, reconcile(state)}
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_cast(:request_sync, state), do: {:noreply, reconcile(state)}

  def handle_cast({:done_starting, ids}, state),
    do: {:noreply, update_in(state.starting, &MapSet.difference(&1, MapSet.new(ids)))}

  @impl true
  def handle_call(:sync, _from, state) do
    {:reply, :ok, reconcile(state)}
  end

  def handle_call(:open_guarded_routes, _from, %{closed_routes: []} = state),
    do: {:reply, {:ok, []}, state}

  def handle_call(:open_guarded_routes, _from, state), do: look_and_reply(state)

  def handle_call({:close_unguarded_routes, starting}, _from, state),
    do: look_and_reply(update_in(state.starting, &MapSet.union(&1, starting)))

  def handle_call({:remove_orphan, container_id}, _from, state) do
    case Map.get(state.orphans, container_id) do
      nil ->
        {:reply, {:error, :not_orphaned}, state}

      entry ->
        case Homelab.Config.orchestrator().undeploy(container_id) do
          :ok ->
            alert(
              :error,
              "Orphaned container removed",
              "Removed orphaned container #{entry.name} (#{container_id}) manually by an administrator.",
              nil
            )

            {:reply, :ok, put_orphans(state, Map.delete(state.orphans, container_id))}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  defp put_orphans(state, orphans) do
    listed =
      for {id, entry} <- orphans do
        %{
          id: id,
          name: entry.name,
          detected_at: entry.detected_at,
          tenant: entry.labels["homelab.tenant"],
          app: entry.labels["homelab.app"]
        }
      end

    :ets.insert(@table, {:orphans, listed})
    %{state | orphans: orphans}
  end

  defp look_and_reply(state) do
    case look_at_routes(state) do
      {%{closed_routes: [_ | _] = closed} = state, :ok} -> {:reply, {:ok, closed}, state}
      {state, :ok} -> {:reply, {:ok, []}, state}
      {state, {:error, reason}} -> {:reply, {:error, reason}, state}
    end
  end

  # The part of a pass that says which routes are closed.
  defp look_at_routes(state) do
    with orchestrator when orchestrator != nil <- Homelab.Config.orchestrator(),
         {:ok, services} <- orchestrator.list_services() do
      placed = placed()
      state = forget_started(state, placed.workloads)
      judged = services |> managed() |> by_id() |> judge()

      close_unguarded_routes(
        state,
        unguarded_apps(judged, placed.workloads, state.starting),
        placed
      )
    else
      nil -> {state, :ok}
      {:error, reason} -> {state, {:error, reason}}
    end
  end

  defp managed(services), do: Enum.filter(services, &(&1.labels["homelab.managed"] == "true"))
  defp by_id(services), do: Map.new(services, &{&1.id, &1})

  defp schedule_tick(interval) when is_integer(interval) do
    Process.send_after(self(), :tick, interval)
  end

  # --- Reconcile pass ---

  defp reconcile(state) do
    case Homelab.Config.orchestrator() do
      nil ->
        state

      orchestrator ->
        # Deployments owned by an in-flight release are left to the saga, and those
        # stopped for a backup or a restore to the run that stopped them. Read before the
        # workloads: a release that finishes between the two reads leaves its row naming a
        # container that a list read before it finished does not have.
        leased = MapSet.union(Releases.leased_deployment_ids(), Hold.held_ids())

        case orchestrator.list_services() do
          {:ok, services} ->
            managed = managed(services)
            actual_by_id = by_id(managed)

            resume_stuck_releases()
            adopt_stranded_pending(leased)
            converge(actual_by_id, leased)
            state = follow_containers(state, actual_by_id, leased)
            sweep_deploying_timeouts(leased)
            sweep_stale_netns(leased)
            reach_dialled_apps()
            state = enforce_ingress_invariant(state, actual_by_id, leased)
            RouteMove.advance(actual_by_id, leased)

            state
            |> apply_default_restart_policy(actual_by_id, leased)
            |> sweep_orphans(orchestrator, managed, leased)
            |> audit_external_bypass()

          {:error, reason} ->
            Logger.error("[Reconciler] list_services failed: #{inspect(reason)}")
            state
        end
    end
  end

  # Resume releases whose lease has expired (e.g. the runner's node crashed). A
  # release with no live owner is re-enqueued; the runner reclaims it or, if it
  # had already failed mid-rollback, drives it to a terminal state. This is what
  # gives stuck `:pending`/in-flight deployments a convergence path.
  #
  # `enqueue_or_log/1`, not `enqueue/1`: Oban has its own physically separate Postgres,
  # and a backend failure there RAISES out of `Oban.insert/1`. This runs first in
  # `reconcile/1`, which runs inside a `handle_info` — so a raise takes the GenServer
  # down and the whole rest of the pass (stranded adoption, convergence, the timeout and
  # netns sweeps, the ingress invariant) never happens. None of those depend on the job
  # queue, and the releases this skips are re-listed on the next tick anyway.
  defp resume_stuck_releases do
    Releases.list_resumable_releases()
    |> Enum.each(&ReleaseRunner.enqueue_or_log/1)
  end

  # 1b. Deployments no release ever covered.
  #
  # `converge_one/2` returns immediately on `external_id: nil` — correctly, since there is
  # no container to compare against — and every other sweep here is likewise about
  # workloads that EXIST. So a row sitting `:pending` with no container and no release is
  # invisible to all of them: nothing deploys it, nothing times it out, nothing complains.
  # It reads on the page as "waiting on a deploy" forever, with an empty Releases tab
  # because there is genuinely nothing to show.
  #
  # It is reachable whenever a planner creates rows and then fails to plan for some of
  # them — a bundle whose second release is refused while the first is in flight is the
  # everyday shape — and the deployment is then stranded even though the whole system is
  # healthy.
  #
  # Three guards, and each is load-bearing:
  #
  #   * NO release has ever named it, in any state. Not "no ACTIVE release": a release
  #     that failed or rolled back is a decision the operator should see and re-run
  #     deliberately, and re-planning it here would loop forever on a deploy that cannot
  #     succeed. Once this plans one, the row has a release and is never picked up again.
  #   * `:pending` for `@stranded_grace_ms`. Planners create rows and then plan, so there
  #     is always a window in which a perfectly healthy deploy looks exactly like this.
  #   * Not leased, like every other sweep.
  defp adopt_stranded_pending(leased) do
    Deployments.list_stranded_pending(stranded_before())
    # `or` short-circuits, so the lease check (a MapSet lookup) runs before the release
    # lookup (a query) and a leased deployment costs nothing to skip.
    |> Enum.reject(
      &(MapSet.member?(leased, &1.id) or not is_nil(Releases.driving_release(&1.id)))
    )
    |> Enum.each(fn deployment ->
      case Deployments.redeploy(deployment) do
        {:ok, _release} ->
          alert(
            :warning,
            "Deployment had no release",
            "#{label(deployment)} was waiting to be deployed with nothing driving it; " <>
              "planning one now.",
            deployment.id
          )

        {:error, reason} ->
          Logger.error(
            "[Reconciler] stranded pending #{deployment.id} could not be planned: " <>
              "#{inspect(reason)}"
          )
      end
    end)
  end

  defp stranded_before,
    do: DateTime.add(DateTime.utc_now(), -stranded_grace_ms(), :millisecond)

  defp stranded_grace_ms,
    do: Application.get_env(:homelab, :reconciler_stranded_grace_ms, @stranded_grace_ms)

  # 1. Status convergence
  defp converge(actual_by_id, leased) do
    Deployments.list_desired_states()
    |> Enum.reject(&MapSet.member?(leased, &1.id))
    |> Enum.each(fn deployment ->
      converge_one(deployment, Map.get(actual_by_id, deployment.external_id))
      # Stamp the heartbeat so the UI reflects that this deployment was reconciled.
      Deployments.mark_reconciled(deployment)
    end)
  end

  defp converge_one(%{external_id: nil}, _service), do: :ok

  defp converge_one(deployment, nil) do
    # Container is gone. If we still expected it up, fail closed. A release that took the
    # deployment since the workloads were listed has just created the one the row names.
    if deployment.status in [:deploying, :running] and
         not Deployments.held_by_release?(deployment.id) do
      transition(deployment, :failed, [:deploying, :running], error: "Container not found")

      alert(
        :error,
        "Deployment container missing",
        "#{label(deployment)}: container #{deployment.external_id} no longer exists; marked failed.",
        deployment.id
      )
    end
  end

  defp converge_one(deployment, service) do
    case service.state do
      :running ->
        if ready?(deployment, service) do
          transition(deployment, :running, [:pending, :deploying])
        else
          demote_if_running(deployment)
        end

      :stopped ->
        transition(deployment, :stopped, [:deploying, :running])

      :failed ->
        transition(deployment, :failed, [:deploying, :running],
          error: "Container reported failed"
        )

      # :pending == created; leave it in :deploying to be retried/timed out. What becomes of
      # one that is :restarting is `follow_containers/3`'s to say.
      _ ->
        :ok
    end
  end

  # A previously-running deployment that is no longer ready (e.g. went unhealthy)
  # is demoted. Its public route is down meanwhile: on Docker Engine Traefik leaves out a
  # container that is not healthy, on Docker Swarm the ingress invariant cuts it.
  defp demote_if_running(deployment) do
    if deployment.status == :running do
      transition(deployment, :deploying, [:running])

      alert(
        :warning,
        "Deployment no longer ready",
        "#{label(deployment)} stopped reporting healthy; it can't be reached through Traefik until it recovers.",
        deployment.id
      )
    end
  end

  # 1c. Rows that say an app is down while its container is up again: Docker restarted it
  # after a crash or with the daemon, or someone started it by hand. The event listener
  # moves a row down on every such stop and never back up, so that is done here, where how
  # long the container has been running can be read. So can how often Docker has restarted
  # it, which tells a container that keeps exiting.
  #
  # Docker Engine only. On Docker Swarm the ingress invariant cuts the route of a service
  # that is down, and granting it again is a service update, which replaces the task that
  # had just come up.
  #
  # A deployment a release is driving is left to the release. A netns child whose donor was
  # re-created is not up, whatever its container says: see `sweep_stale_netns/1`.
  defp follow_containers(state, actual_by_id, leased) do
    if swarm?() do
      state
    else
      state = %{state | settled: Map.take(state.settled, Map.keys(actual_by_id))}

      Deployments.list_with_container()
      |> Enum.filter(fn deployment ->
        to_follow?(deployment, Map.get(actual_by_id, deployment.external_id)) and
          not MapSet.member?(leased, deployment.id) and
          not Netns.stale?(deployment, deployment.network_parent) and
          is_nil(Releases.active_release_driving(deployment.id))
      end)
      |> Enum.reduce(state, &follow_container/2)
    end
  end

  defp to_follow?(_deployment, %{state: :restarting}), do: true
  defp to_follow?(%{status: status}, %{state: :running}), do: status in [:failed, :stopped]
  defp to_follow?(_deployment, _gone_or_down), do: false

  defp follow_container(%{external_id: id} = deployment, state) do
    case Homelab.Config.orchestrator().get_service(id) do
      {:ok, %{state: :running} = service} ->
        restarts = Map.get(service, :restarts, 0)
        # The count starts at 0 again when someone starts the container.
        settled = Map.update(state.settled, id, restarts, &min(&1, restarts))
        relapse = if restarts > 0, do: relapse_of(state, deployment)
        window_ms = recovery_window_ms(relapse)
        told? = keeps_exiting?(deployment) or match?(%{told?: true}, relapse)

        if back_up?(deployment, service, window_ms) do
          recover(%{state | settled: Map.put(settled, id, restarts)}, deployment, %{
            window_ms: window_ms,
            told?: told? and restarts > 0
          })
        else
          report_exits(deployment, service, restarts - settled[id], told?)
          %{state | settled: settled}
        end

      {:ok, _down_again} ->
        state

      {:error, reason} ->
        Logger.warning(
          "[Reconciler] container of deployment ##{deployment.id} not read: #{inspect(reason)}"
        )

        state
    end
  end

  defp back_up?(deployment, service, window_ms) do
    deployment.status in [:failed, :stopped] and
      Map.get(service, :health, :none) in [:healthy, :none] and ran_for?(service, window_ms)
  end

  # None for a container that is waiting to be started again.
  defp ran_for?(%{started_at: %DateTime{} = started_at}, window_ms),
    do: age_ms(started_at) >= window_ms

  defp ran_for?(_service, _window_ms), do: false

  # Written only while the row still names the container that was looked at: a Stop clears it.
  defp recover(state, deployment, recovery) do
    transition(deployment, :running, [:failed, :stopped],
      error: nil,
      container: deployment.external_id
    )

    put_in(state.recoveries[deployment.id], Map.put(recovery, :at, DateTime.utc_now()))
  end

  # The recovery that did not last: the app went down again soon after it was reported up.
  defp relapse_of(state, deployment) do
    down_since =
      if deployment.status == :running,
        do: DateTime.utc_now(),
        else: deployment.status_changed_at

    with %{at: at} = recovery <- state.recoveries[deployment.id],
         true <- DateTime.diff(down_since, at, :millisecond) < @relapse_ms do
      recovery
    else
      _ -> nil
    end
  end

  # How long a container has to have been running for its app to be reported up again.
  #
  # An app that runs for a minute and then crashes, over and over, would otherwise go up and
  # down on the page for as long as Docker restarts it, with an entry in the activity log
  # each time. The window doubles while it keeps coming down again soon after, so it soon
  # stays reported down until it has settled. A start by someone counts no restarts, and is
  # judged afresh.
  defp recovery_window_ms(nil), do: stable_ms()
  defp recovery_window_ms(%{window_ms: window_ms}), do: min(window_ms * 2, @relapse_ms)

  # A container that exits every time Docker starts it: `restarts` times since it last
  # stayed up. Told once, also when the app was reported up in between, and the row follows
  # the exit code after that. The daemon says the code only while it waits to start the
  # container again.
  #
  # A row that is failed for another reason keeps that reason. The one the event listener
  # writes is the first of the exits counted here.
  defp report_exits(deployment, service, restarts, told?) do
    code = Map.get(service, :exit_code)

    cond do
      keeps_exiting?(deployment) ->
        follow_exits(deployment, code)

      restarts > @restarts_tolerated and not failed_otherwise?(deployment) ->
        text = keeps_exiting(deployment, code)

        if fail_for_exits(deployment, text) == :ok and not told? do
          alert(
            :error,
            "Container keeps exiting",
            "#{label(deployment)}: #{text}",
            deployment.id
          )
        end

      true ->
        :ok
    end
  end

  # Keeps what the row says of a container that is known to keep exiting.
  defp follow_exits(_deployment, nil), do: :ok

  defp follow_exits(deployment, code) do
    text = keeps_exiting(deployment, code)
    if deployment.error_message != text, do: fail_for_exits(deployment, text)
  end

  defp failed_otherwise?(deployment) do
    deployment.status == :failed and
      not DockerEventListener.exit_error?(deployment.error_message)
  end

  defp fail_for_exits(deployment, text) do
    with {:ok, _} <-
           Deployments.transition_status(
             deployment,
             :failed,
             [:pending, :deploying, :running, :stopped, :failed],
             error: text,
             container: deployment.external_id
           ),
         do: broadcast(deployment.id, :failed)
  end

  @keeps_exiting "The container keeps exiting"

  defp keeps_exiting?(%{status: :failed, error_message: @keeps_exiting <> _}), do: true
  defp keeps_exiting?(_deployment), do: false

  # With what may have changed around the app since it last came up.
  defp keeps_exiting(deployment, code) do
    case RouteMoveFailure.crashed(deployment) do
      nil -> keeps_exiting(code)
      cause -> "#{keeps_exiting(code)} #{cause}"
    end
  end

  # Nil for a container that is running between two exits.
  defp keeps_exiting(code) when code in [nil, 0] do
    "#{@keeps_exiting}#{if code == 0, do: " without an error"}, and Docker starts it again " <>
      "each time. If it is meant to finish, set its restart policy to Never or On failure."
  end

  defp keeps_exiting(code) do
    "#{@keeps_exiting} with code #{code}. Docker starts it again each time, with growing pauses."
  end

  # 1d. Containers created while `on-failure` was the default restart policy, for a
  # deployment that has no policy of its own. Each container is looked at once.
  defp apply_default_restart_policy(state, actual_by_id, leased) do
    if Homelab.Config.orchestrator() == DockerEngine do
      known = MapSet.intersection(state.policy_checked, MapSet.new(Map.keys(actual_by_id)))

      checked =
        Deployments.list_desired_states()
        |> Enum.filter(fn deployment ->
          is_nil(deployment.restart_policy_override) and
            match?(%{state: :running}, Map.get(actual_by_id, deployment.external_id)) and
            not MapSet.member?(known, deployment.external_id) and
            not MapSet.member?(leased, deployment.id) and
            default_restart_policy_applied?(deployment)
        end)
        |> MapSet.new(& &1.external_id)

      %{state | policy_checked: MapSet.union(known, checked)}
    else
      state
    end
  end

  defp default_restart_policy_applied?(deployment) do
    case DockerEngine.apply_default_restart_policy(deployment.external_id) do
      :ok ->
        true

      {:error, reason} ->
        Logger.warning(
          "[Reconciler] restart policy of deployment ##{deployment.id} not set: #{inspect(reason)}"
        )

        false
    end
  end

  defp swarm?, do: Homelab.Config.orchestrator() == DockerSwarm

  # 2. Deploying timeout, measured from when the row entered `:deploying`.
  #
  # Only for a deploy or start that has not reached `:running`. A running workload that
  # stopped reporting ready is demoted to `:deploying` (`demote_if_running/1`, and the
  # event listener's unhealthy event), and comes back to `:running` by itself once ready;
  # no deploy of it timed out.
  #
  # A row whose `status_changed_from` is nil was not moved into `:deploying` by any write
  # that recorded where it came from: it was inserted that way, or was `:deploying` when
  # the column was added and its history was never recorded. Not knowing whether it is a
  # deploy at all, the timeout leaves it alone.
  defp sweep_deploying_timeouts(leased) do
    Deployments.list_desired_states()
    |> Enum.reject(&MapSet.member?(leased, &1.id))
    |> Enum.filter(&(&1.status == :deploying and &1.status_changed_from not in [nil, :running]))
    |> Enum.each(fn deployment ->
      if age_ms(deployment.status_changed_at) >= deploying_timeout_ms() do
        transition(deployment, :failed, [:deploying], error: "Deploy timed out")

        alert(
          :error,
          "Deploy timed out",
          "#{label(deployment)} did not become ready within #{div(deploying_timeout_ms(), 1000)}s; marked failed.",
          deployment.id
        )
      end
    end)
  end

  # 2b. Stale network namespaces.
  #
  # A container that joins another's namespace embeds that container's ID in its create
  # payload. When the donor is re-created the id moves, and every child is left naming a
  # container that no longer exists — Docker refuses to start such a container outright
  # ("cannot join network of a non running container"), so the child is not degraded, it
  # is unstartable. Nothing about the child's own row looks wrong, and its restart
  # policy will retry forever without ever succeeding.
  #
  # This is the convergence path for that: mark it failed with an error that names the
  # real cause, and re-drive the whole stack so the children are re-created against the
  # donor's current container.
  #
  # ## Why an active release is left alone, lease or no lease
  #
  # A stale pin is not drift while a release is in flight over the stack — it is that
  # release's own half-finished work. `redeploy_netns_stack/2` re-creates the donor
  # (minting a new container id) several steps BEFORE it re-creates the children that
  # name it, so every child is stale for the whole span in between, by construction.
  # Re-driving on that evidence supersedes the release that was about to fix it and
  # plans an identical one, which re-creates the donor, which makes the children stale
  # again. That is the Gluetun loop: a 27-step Media stack died at its donor's health
  # gate every time, and no release ever reached its children.
  #
  # The lease set cannot carry this on its own. A superseded runner cannot be pulled out
  # of a step, so the successor snoozes on `deployment_leased_elsewhere?/2` — sitting
  # `:planning` with NO lease of its own — for as long as the outgoing runner is inside
  # the donor's health gate, which for a VPN donor is minutes. It is unleased and
  # supersedable during precisely the window this sweep would fire in.
  #
  # So the guard is the release, not the lease: the child's own, or its donor's, since
  # the donor's is what invalidates the pin.
  #
  # ## Why a stack whose newest release failed is not re-driven
  #
  # A stack release that fails brings the whole previous stack back, donor first
  # (`ReleaseSteps.SetAsideStack`), so it leaves no stale pin. One that did not settle
  # cleanly can: a rollback that could not bring the previous stack back, or a release an
  # operator abandoned after it re-created the donor, which stops and gives back nothing.
  # Re-driving such a stack plans the same release again: it re-creates the donor,
  # restarting everything in its namespace, and may fail the same way, on every pass. So
  # a stale pin left by a failed release is reported once, on the child, and the stack
  # waits for an operator to deploy it again. A release that then succeeds re-creates the
  # children and clears the pin.
  defp sweep_stale_netns(leased) do
    Netns.stale_children()
    |> Enum.reject(&owned_by_release?(&1, leased))
    |> Enum.group_by(& &1.network_parent_id)
    |> Enum.each(fn {donor_id, children} ->
      case Releases.driving_release(donor_id) do
        %{status: status} = release when status in @failed_release_statuses ->
          hold_stale_stack(children, release)

        _drift ->
          redrive_stale_stack(children)
      end
    end)
  end

  defp hold_stale_stack(children, release) do
    Enum.each(children, fn child ->
      error =
        "Its network container was re-created by a deploy that then failed " <>
          "(#{release.error_message}), so this container can no longer start. " <>
          "Deploy the stack again once the cause is fixed."

      case Deployments.transition_status(
             child,
             :failed,
             [:pending, :deploying, :running, :stopped],
             error: error
           ) do
        {:ok, _} ->
          broadcast(child.id, :failed)

          alert(
            :error,
            "Network container re-created by a failed deploy",
            "#{label(child)}: #{error}",
            child.id
          )

        {:noop, _} ->
          :ok
      end
    end)
  end

  defp redrive_stale_stack(children) do
    Enum.each(children, fn child ->
      transition(child, :failed, [:pending, :deploying, :running, :stopped],
        error:
          "Its network container was re-created, so this container can no longer start. " <>
            "Re-deploying the stack."
      )

      alert(
        :warning,
        "Network container re-created",
        "#{label(child)}: the container whose network it shares was replaced; re-deploying " <>
          "the stack so it can start again.",
        child.id
      )
    end)

    # One release per stack, driven from any member — it resolves the donor itself.
    case Deployments.redeploy_netns_stack(hd(children)) do
      {:ok, _release} ->
        :ok

      {:error, reason} ->
        Logger.error("[Reconciler] stale netns redeploy failed: #{inspect(reason)}")
    end
  end

  # Before the move, which takes an app off the network it shares with HIAB.
  defp reach_dialled_apps do
    with {:error, reason} <- DialledApps.join_networks() do
      Logger.error("[Reconciler] HIAB cannot reach apps its settings name: #{inspect(reason)}")
    end
  end

  # 3. Ingress invariant — the single, idempotent owner of external reachability.
  # Held by a release: leased under one, or named by one that is active but not holding
  # a lease yet — the successor's snooze window, which is where the loop lived.
  defp owned_by_release?(child, leased) do
    MapSet.member?(leased, child.id) or
      Releases.active_release_driving(child.id) != nil or
      Releases.active_release_driving(child.network_parent_id) != nil
  end

  # A deployment a release holds is left to the release, as convergence leaves it. Its
  # workload is being replaced: on Docker Swarm a route change is itself a service
  # update, and one posted while the release's update runs replaces it, so the update a
  # failed deploy rolls back to would be its own.
  #
  # That includes a release interrupted while the previous container is set aside, which
  # holds no lease until it is resumed: that container is stopped, and is to come back as
  # it was.
  #
  # One whose workload is not on this host has no endpoint to attach or detach. Neither has a
  # container in another's network: its routes, and their guards, are in the labels of that
  # one, which answers for it.
  #
  # Traefik is told first to close every route without its guard, held by a release or not.
  # A release whose new container has the guard has its route open at the next pass.
  #
  # Afterwards the apps found without their guard are the ones recorded so. One that was
  # not looked at keeps what was recorded of it.
  #
  # What is on which network is read once, and Docker is asked about an app only when
  # something is not where it belongs.
  defp enforce_ingress_invariant(state, actual_by_id, leased) do
    placed = placed()
    judged = judge(actual_by_id)
    state = forget_started(state, placed.workloads)
    unguarded = unguarded_apps(judged, placed.workloads, state.starting)
    {state, _closed} = close_unguarded_routes(state, unguarded, placed)

    judged
    |> Enum.flat_map(&enforce_judged(&1, leased, placed))
    |> Enum.map(& &1.id)
    |> Deployments.clear_unguarded_except()
    |> Enum.each(&broadcast(&1.id, &1.status))

    if placed.traefik != :unknown, do: report_closed_by(judged, unguarded)
    state
  end

  # Each deployment that has a route, or whose workload has, with the workload its row names
  # and the apps in it that lack their check.
  defp judge(actual_by_id) do
    named = Deployments.list_ingress_deployments()

    for deployment <- named ++ still_routed(actual_by_id, named),
        workload <- [actual_by_id[deployment.external_id]],
        not Netns.shares_network?(deployment, workload),
        do: {deployment, workload, unguarded_routes(deployment, workload)}
  end

  # Closes the routes of the apps `unguarded`, and opens every other.
  #
  # Without the list of what is there nothing is opened or closed: a container beside the one
  # a row names would be missed, and what is closed for it would open.
  defp close_unguarded_routes(state, _unguarded, %{traefik: :unknown, unread: reason}),
    do: {state, {:error, reason}}

  defp close_unguarded_routes(state, unguarded, placed) do
    routes = for {_app, routes} <- unguarded, route <- routes, do: route
    apps = MapSet.new(unguarded, fn {app, _routes} -> to_string(app.id) end)

    close_routes(state, routes, {placed, others(placed.workloads, apps)})
  end

  # The apps `judged` without their check, and those in any other container of an app that
  # runs or is about to, each with the routes that are to be closed for it.
  #
  # A container that is down can come up again, so its routes are closed too, except for an
  # address that another app has now, with its check in place: that one is served.
  #
  # A path of that address stays closed. Docker can start the container before HIAB looks
  # again, with its daemon for example. Where Traefik reaches it on its space's network, the
  # path would be served without its check until then. The address itself is not, when the two
  # apps differ in their check: the router of both has the same name, and Traefik leaves out
  # one that two containers define differently.
  defp unguarded_apps(judged, workloads, starting) do
    by_id = Map.new(workloads, &{&1.id, &1})
    lacking = for {_, %{}, [_ | _]} = entry <- judged, do: entry

    {down, up} =
      Enum.split_with(lacking, fn {deployment, %{id: id}, _apps} ->
        stays_down?(deployment, by_id[id], starting)
      end)

    apps = &Enum.flat_map(&1, fn {_deployment, _workload, apps} -> apps end)

    apps.(up) ++
      without_served(apps.(down), judged, by_id) ++ judge_beside(judged, workloads, starting)
  end

  defp without_served([], _judged, _by_id), do: []

  defp without_served(apps, judged, by_id) do
    served = served_rules(judged, by_id)

    for {app, routes} <- apps,
        routes = Enum.reject(routes, &(&1.rule in served)),
        routes != [],
        do: {app, routes}
  end

  # What the apps in running containers are served at, where none lacks its check.
  defp served_rules(judged, by_id) do
    for {deployment, %{id: id, labels: labels}, []} <- judged,
        match?(%{running?: true}, by_id[id]),
        {_app, routes} <- SpecBuilder.own_routes(deployment, labels),
        route <- routes,
        into: MapSet.new(),
        do: route.rule
  end

  # A release, a backup and an operator's restart start a container again that they stopped.
  defp stays_down?(%{id: deployment_id}, %{down?: true, id: id}, starting) do
    id not in starting and not Hold.held?(deployment_id) and
      not OperatorAction.running?(deployment_id) and
      is_nil(Releases.active_release_driving(deployment_id))
  end

  defp stays_down?(_deployment, _up_or_unknown, _starting), do: false

  # A row names one container, and its app can have another: the previous one while a deploy
  # replaces it, from the moment that fails and it runs again, or one that could not be
  # removed. On Swarm the two are specs of one service.
  defp judge_beside(judged, workloads, starting) do
    named = for {_deployment, %{id: id}, _apps} <- judged, into: MapSet.new(), do: id

    running =
      for workload <- workloads,
          workload.running? or workload.id in starting,
          workload.id not in named,
          do: {workload.id, workload.labels}

    going_back =
      for %{previous_labels: %{} = labels} = workload <- workloads,
          workload.updating? or workload.id in starting,
          do: {workload.id, labels}

    beside =
      for {external_id, labels} <- running ++ going_back,
          {id, ""} <- [Integer.parse(labels["homelab.deployment_id"] || "")],
          SpecBuilder.carries_http_routes?(labels),
          do: {id, external_id, labels}

    deployments = beside |> Enum.map(&elem(&1, 0)) |> Deployments.list_by_ids()
    by_id = Map.new(deployments, &{&1.id, &1})

    for {id, external_id, labels} <- beside,
        deployment = by_id[id],
        unguarded <-
          SpecBuilder.unguarded_routes(%{deployment | external_id: external_id}, labels),
        do: unguarded
  end

  # A container that runs is found as such, and one that is gone never will be. The release
  # says when it is done with the others (`done_starting/1`). A service counts as going back
  # for as long as the release that said so.
  defp forget_started(%{starting: starting} = state, workloads) do
    if workloads == [] or MapSet.size(starting) == 0 do
      state
    else
      waiting =
        for %{id: id} = workload <- workloads,
            id in starting,
            still_starting?(workload),
            into: MapSet.new(),
            do: id

      %{state | starting: waiting}
    end
  end

  defp still_starting?(%{kind: :container, running?: running?}), do: not running?

  defp still_starting?(%{kind: :service, labels: labels}) do
    case Integer.parse(labels["homelab.deployment_id"] || "") do
      {id, ""} -> Releases.active_release_driving(id) != nil
      _not_ours -> false
    end
  end

  # What Traefik has beside the closed routes: the routers of everything that runs, but not
  # those of the apps that are closed.
  defp others(workloads, closed_apps) do
    for %{running?: true, labels: labels} = workload <- workloads,
        router <- SpecBuilder.http_routers(labels),
        (router.owner || labels["homelab.deployment_id"]) not in closed_apps,
        do: {if(workload.kind == :service, do: "swarm", else: "docker"), router}
  end

  # The apps whose record of an unguarded route stays.
  defp enforce_judged({deployment, workload, unguarded}, leased, placed) do
    if workload == nil or MapSet.member?(leased, deployment.id) or
         Deployments.held_by_release?(deployment.id) do
      [deployment | Netns.children(deployment) ++ Netns.not_left_yet(deployment)]
    else
      unguarded = for {app, _routes} <- unguarded, do: app
      enforce_route(deployment, workload, unguarded, placed)
      unguarded
    end
  end

  defp unguarded_routes(_deployment, nil), do: []

  defp unguarded_routes(deployment, workload),
    do: SpecBuilder.unguarded_routes(deployment, workload.labels)

  # What is closed is looked at again on every pass while anything is. Once nothing is, and
  # that is written, it is left alone.
  defp close_routes(state, _routes, {%{traefik: nil}, _others}),
    do: {%{state | closed_routes: :unknown}, :ok}

  defp close_routes(%{closed_routes: []} = state, [], _placed), do: {state, :ok}

  defp close_routes(state, routes, {_placed, others}) do
    case Infrastructure.close_routes(routes, others) do
      :ok ->
        {%{state | closed_routes: routes}, :ok}

      {:error, reason} ->
        Logger.error("[Reconciler] unguarded routes not closed: #{inspect(reason)}")
        {%{state | closed_routes: :unknown}, {:error, reason}}
    end
  end

  # Deployments whose workload has routes though no name is left to route: the domain was
  # removed, which is how an app is made internal, and no deploy has applied it.
  defp still_routed(actual_by_id, named) do
    named = MapSet.new(named, & &1.id)

    Enum.filter(Deployments.list_with_container(), fn deployment ->
      workload = Map.get(actual_by_id, deployment.external_id)

      deployment.id not in named and workload != nil and
        SpecBuilder.carries_http_routes?(workload.labels)
    end)
  end

  # Every workload, the networks of each by its id, and those of Traefik: nil without one, and
  # `:unknown` when Docker does not say.
  defp placed do
    case Network.survey(Infrastructure.internal_network()) do
      {:ok, workloads} ->
        traefik = Enum.find(workloads, &(Infrastructure.traefik_container() in &1.names))

        %{
          workloads: workloads,
          by_id: Map.new(workloads, &{&1.id, &1.networks}),
          traefik: traefik && traefik.networks
        }

      {:error, reason} ->
        Logger.warning(
          "[Reconciler] every route is checked on its own, and no address is closed or " <>
            "opened, because Docker does not list what is on which network: #{inspect(reason)}"
        )

        %{workloads: [], by_id: %{}, traefik: :unknown, unread: reason}
    end
  end

  # A container waiting to be started again is never attached: the daemon would give it an
  # endpoint with no run behind it, which outlives the container and keeps the network from
  # being removed. That is also why one known to be attached is not asked for again: it may
  # have exited since it was listed.
  defp enforce_route(deployment, workload, unguarded, placed) do
    network = RouteNetwork.of_labels(workload.labels) || RouteNetwork.name(deployment)
    attached? = attached?(workload, network, placed)

    cond do
      unguarded != [] ->
        case take_off(workload, network, attached?) do
          :ok ->
            report_unguarded(deployment, unguarded)

          {:error, reason} ->
            Logger.error(
              "[Reconciler] unguarded deployment ##{deployment.id} not taken off Traefik: " <>
                inspect(reason)
            )
        end

      not ingress_desired?(deployment) ->
        workload |> take_off(network, attached?) |> log_not_enforced(deployment)

      attached? == true ->
        network |> reach_from_traefik(placed) |> log_not_enforced(deployment)

      workload.state == :restarting ->
        :ok

      true ->
        deployment
        |> Deployments.ensure_ingress_membership(workload.labels)
        |> log_not_enforced(deployment)
    end
  end

  defp log_not_enforced({:error, reason}, deployment) do
    Logger.warning(
      "[Reconciler] route of deployment ##{deployment.id} not enforced: #{inspect(reason)}"
    )
  end

  defp log_not_enforced(_enforced, _deployment), do: :ok

  # Told once for each app. Not while a release is about to replace the workload: a save
  # changes the access mode first and plans its deploy after.
  defp report_unguarded(deployment, unguarded) do
    shared =
      if Netns.children(deployment) == [],
        do: "",
        else:
          " Until then no app that uses the network of #{label(deployment)} can be reached " <>
            "through Traefik."

    for app <- unguarded,
        is_nil(Releases.active_release_driving(deployment.id)),
        is_nil(Releases.active_release_driving(app.id)),
        Deployments.record_unguarded(app) == :recorded do
      broadcast(app.id, app.status)

      alert(
        :warning,
        "Taken off Traefik",
        "#{label(app)}: #{Deployments.unguarded_reason(app)}#{shared}",
        app.id
      )
    end
  end

  # An app at an address that is closed for another one, whose container has a route for it
  # without its check. Told once for each app, and not while a release is about to replace the
  # container of either. What lacks a check in the app's own container is told by
  # `report_unguarded/2`.
  defp report_closed_by(judged, unguarded) do
    closed = closed_for_others(judged, unguarded)

    for {_id, {app, by}} <- closed,
        is_nil(Releases.active_release_driving(app.id)),
        is_nil(Releases.active_release_driving(by.id)),
        Deployments.record_closed_by(app, by) == :recorded do
      broadcast(app.id, app.status)

      alert(
        :warning,
        "Address closed",
        "#{label(app)}: #{Deployments.closed_by_reason(by.id)}",
        app.id
      )
    end

    closed
    |> Map.keys()
    |> Deployments.clear_closed_by_except()
    |> Enum.each(&broadcast(&1.id, &1.status))
  end

  # Each such app, by its id, with the one it is closed for.
  defp closed_for_others(_judged, []), do: %{}

  defp closed_for_others(judged, unguarded) do
    closing = for {app, routes} <- unguarded, route <- routes, do: {route, app}

    for {deployment, %{labels: labels}, []} <- judged,
        {app, routes} <- SpecBuilder.own_routes(deployment, labels),
        not Enum.any?(closing, fn {_route, by} -> by.id == app.id end),
        by = closed_by(MapSet.new(routes, & &1.rule), closing),
        into: %{},
        do: {app.id, {app, by}}
  end

  # A closed path of a host is one of the app that has the whole host, unless it is there for
  # the other app.
  defp closed_by(rules, closing) do
    Enum.find_value(closing, fn {route, by} ->
      host = SpecBuilder.host_rule(route)

      if route.rule in rules or (host in rules and not path_on_other_host?(by, route, host)),
        do: by
    end)
  end

  # Whether the settings of `app` give it that path and not the host.
  defp path_on_other_host?(app, route, host) do
    rules = SpecBuilder.current_rules(app)
    route.rule in rules and host not in rules
  end

  # Whether the workload is on `network`, or `:unknown` when nothing says what it is on.
  defp attached?(workload, network, placed) do
    case Map.get(placed.by_id, workload.id) || workload[:networks] do
      nil -> :unknown
      networks -> network in networks
    end
  end

  defp take_off(_workload, _network, false), do: :ok

  defp take_off(workload, network, _attached_or_unknown),
    do: Deployments.sever_route(workload.id, workload.labels, network)

  # Without a Traefik container there is nothing to connect.
  defp reach_from_traefik(_network, %{traefik: nil}), do: :ok

  defp reach_from_traefik(network, %{traefik: traefik}) do
    if (is_list(traefik) and network in traefik) or not RouteNetwork.route_network?(network),
      do: :ok,
      else: RouteNetwork.prepare(network, :known)
  end

  # Whether the app is up does not decide this on Docker Engine. Traefik leaves out a
  # container that is not running or not healthy yet by itself, and looks a container's
  # address up only when one starts, dies or changes health: one taken off the network while
  # it is down and attached again once it is up keeps the wrong address until the next such
  # event. What does decide it is whether the deployment should have a route.
  #
  # On Docker Swarm a service has its route only while it is `:running`.
  #
  # A donor's endpoint serves its children, so it stays whatever the donor's own route does.
  # One that would serve any of them without its guard never gets here (`enforce_route/4`):
  # the labels of a running container cannot be changed, so the only way to stop serving one
  # of them is to stop serving them all.
  defp ingress_desired?(deployment) do
    (Deployments.ingress_published?(deployment) and
       (not swarm?() or deployment.status == :running)) or
      Deployments.carries_child_routes?(deployment)
  end

  # 4. Orphan sweep. Behaviour depends on the sweep mode (see moduledoc).
  defp sweep_orphans(state, orchestrator, managed, leased) do
    mode = sweep_mode()

    case mode do
      :paused ->
        # Do nothing this pass; retain timestamps (grace resets on arming anyway).
        %{state | sweep_mode: :paused}

      _ ->
        desired_ids = MapSet.new(Deployments.list_all_external_ids())
        existing_ids = MapSet.new(Deployments.list_all_ids())

        orphans =
          managed
          |> Enum.reject(&MapSet.member?(desired_ids, &1.id))
          |> Enum.reject(&adoption_protected?(&1, leased, existing_ids))

        now = System.monotonic_time(:millisecond)
        grace = orphan_grace_ms()

        # Arming resets every recorded orphan's grace clock, so an orphan first
        # seen while in sever-only mode is not deleted on the first armed tick.
        prior =
          if mode == :armed and state.sweep_mode != :armed do
            Map.new(state.orphans, fn {id, entry} -> {id, %{entry | first_seen: now}} end)
          else
            state.orphans
          end

        new_orphans =
          Enum.reduce(orphans, %{}, fn container, acc ->
            case Map.get(prior, container.id) do
              nil ->
                route = sever_orphan_route(container)

                alert(
                  :warning,
                  "Orphaned container detected",
                  detected_body(container, route, mode),
                  nil
                )

                Map.put(acc, container.id, orphan_entry(container, now))

              %{first_seen: first_seen} = entry
              when mode == :armed and now - first_seen >= grace ->
                _ = orchestrator.undeploy(container.id)

                alert(
                  :error,
                  "Orphaned container removed",
                  "Removed orphaned container #{entry.name} (#{container.id}) after grace period.",
                  nil
                )

                acc

              entry ->
                # Sever-only, or armed-but-still-within-grace: keep tracking it.
                Map.put(acc, container.id, entry)
            end
          end)

        put_orphans(%{state | sweep_mode: mode}, new_orphans)
    end
  end

  defp orphan_entry(container, now) do
    %{
      first_seen: now,
      detected_at: DateTime.utc_now(),
      name: container.name,
      labels: container.labels || %{}
    }
  end

  defp detected_body(container, route, mode) do
    "Container #{container.name} (#{container.id}) has no deployment record. " <>
      "#{route_text(route)} #{fate(mode)}"
  end

  defp route_text(:severed), do: "Its public route was severed."

  defp route_text(:tcp_only),
    do:
      "It still answers on its TCP route: HIAB does not cut one, because connections over it " <>
        "stay open. It does until the container is removed."

  defp route_text({:error, reason}),
    do: "Its public route could not be severed: #{inspect(reason)}."

  defp fate(:armed), do: "It will be removed after the grace period."

  defp fate(_sever_only),
    do:
      "It will NOT be removed automatically (sweep mode: sever-only). Review it under " <>
        "Settings → Danger Zone."

  defp sweep_mode do
    case Settings.get(@sweep_mode_setting, "sever_only") do
      "armed" -> :armed
      "paused" -> :paused
      _ -> :sever_only
    end
  end

  # Never reap a container that is being adopted (stamped `homelab.adopted=true`)
  # or whose `homelab.deployment_id` label points at a deployment row that still
  # exists (leased or not) — the saga owns its lifecycle and its external_id may
  # not be persisted yet. Closes the data-loss window during adoption cutover.
  defp adoption_protected?(%{labels: labels}, leased, existing_ids) do
    labels = labels || %{}

    Map.get(labels, "homelab.adopted") == "true" or
      case Integer.parse(Map.get(labels, "homelab.deployment_id", "")) do
        {id, ""} -> MapSet.member?(leased, id) or MapSet.member?(existing_ids, id)
        _ -> false
      end
  end

  # Severs by detaching the ORPHAN ITSELF from the network its Traefik label names, which is
  # where Traefik reaches it: its route network, or the system network for a container
  # created before route networks existed or carrying no label.
  defp sever_orphan_route(%{id: container_id, labels: labels}) do
    network = RouteNetwork.of_labels(labels) || Infrastructure.internal_network()

    if RouteNetwork.tcp_only?(labels) do
      :tcp_only
    else
      with :ok <- Deployments.sever_route(container_id, labels, network), do: :severed
    end
  end

  # 5. External-bypass audit (alert once per deployment)
  defp audit_external_bypass(state) do
    new_flagged =
      Deployments.list_desired_states()
      |> Enum.reduce(state.flagged_bypass, fn deployment, flagged ->
        bypass = bypass_kind(deployment)

        if deployment.status == :running and bypass != nil and
             not MapSet.member?(flagged, deployment.id) do
          alert(
            :warning,
            "External port bypass",
            bypass_message(bypass, deployment),
            deployment.id
          )

          MapSet.put(flagged, deployment.id)
        else
          flagged
        end
      end)

    %{state | flagged_bypass: new_flagged}
  end

  # Keyed off the EFFECTIVE exposure, not the template's: the per-deployment override is
  # what actually decides how this deployment is reached, so reading the (shared)
  # template default would audit a mode the deployment isn't in.
  # A container in another container's namespace has no ports of its own to bypass with:
  # everything it listens on is reachable only through its donor, and for the case this
  # exists for (a VPN client) that donor is the thing enforcing the tunnel. Auditing it
  # as an external bypass would be exactly backwards.
  defp bypass_kind(%{network_parent_id: parent_id}) when not is_nil(parent_id), do: nil

  defp bypass_kind(deployment) do
    case Access.effective_exposure(deployment) do
      # Every port the container listens on is a host port — there is no published-flag
      # to consult, and nothing narrower than "all of them" was ever requested.
      :host_network ->
        :host_network

      :service ->
        nil

      _ ->
        if Enum.any?(Access.effective_ports(deployment), &(&1["published"] == true)),
          do: :host_ports,
          else: nil
    end
  end

  defp bypass_message(:host_network, deployment) do
    "#{label(deployment)} runs on the host's network, so every port it listens on is reachable on the host without going through Traefik. Consider routing via Traefik instead, unless it needs host networking for discovery (mDNS/SSDP/DHCP)."
  end

  defp bypass_message(:host_ports, deployment) do
    "#{label(deployment)} publishes host ports, which are reachable without going through Traefik. Consider routing via Traefik instead."
  end

  # --- Readiness ---

  defp ready?(deployment, service) do
    if SpecBuilder.declares_healthcheck?(Access.effective_health_check(deployment)) do
      case Map.get(service, :health, :none) do
        :healthy -> true
        h when h in [:starting, :unhealthy] -> false
        :none -> up?(deployment)
      end
    else
      up?(deployment)
    end
  end

  # For a running container that reports no health. Nothing it reports can say it stopped
  # being ready, so an app that is already `:running` stays so until its container stops.
  # One that is starting is ready once it has been starting for `stable_ms/0`.
  defp up?(%{status: :running}), do: true
  defp up?(deployment), do: age_ms(deployment.status_changed_at) >= stable_ms()

  # Timing windows are overridable via `config :homelab, :reconciler` (used by tests).
  defp deploying_timeout_ms, do: cfg(:deploying_timeout_ms, @deploying_timeout_ms)
  defp orphan_grace_ms, do: cfg(:orphan_grace_ms, @orphan_grace_ms)
  defp stable_ms, do: cfg(:stable_ms, @stable_ms)

  defp cfg(key, default) do
    :homelab
    |> Application.get_env(:reconciler, [])
    |> Keyword.get(key, default)
  end

  defp age_ms(%DateTime{} = t), do: DateTime.diff(DateTime.utc_now(), t, :millisecond)

  # --- DB transition + broadcast ---

  defp transition(deployment, to, from_states, opts \\ []) do
    case Deployments.transition_status(deployment, to, from_states, opts) do
      {:ok, _updated} ->
        broadcast(deployment.id, to)
        :ok

      {:noop, _} ->
        :ok
    end
  end

  defp broadcast(deployment_id, status) do
    Phoenix.PubSub.broadcast(
      Homelab.PubSub,
      @pubsub_topic,
      {:deployment_status, deployment_id, status}
    )
  end

  # --- Alerting ---

  defp alert(level, title, body, deployment_id) do
    meta = if deployment_id, do: %{deployment_id: deployment_id}, else: %{}
    log_level = if level == :error, do: :error, else: :warn
    apply(ActivityLog, log_level, ["reconciler", "#{title}: #{body}", meta])

    severity = if level == :error, do: "error", else: "warning"
    notify_admins(title, body, severity, deployment_id)
    :ok
  end

  defp notify_admins(title, body, severity, deployment_id) do
    link = if deployment_id, do: "/deployments/#{deployment_id}", else: "/activity"

    for user <- Accounts.list_admins() do
      Notifications.create(%{
        user_id: user.id,
        title: title,
        body: body,
        severity: severity,
        link: link
      })
    end

    :ok
  rescue
    _ -> :ok
  end

  defp label(deployment) do
    cond do
      is_binary(deployment.domain) and deployment.domain != "" ->
        deployment.domain

      match?(%{app_template: %{name: name}} when is_binary(name), deployment) ->
        deployment.app_template.name

      true ->
        "deployment ##{deployment.id}"
    end
  end
end
