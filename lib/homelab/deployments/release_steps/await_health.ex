defmodule Homelab.Deployments.ReleaseSteps.AwaitHealth do
  @moduledoc """
  Blocks until a deployment's container is ready — `:healthy` when the template
  declares a healthcheck, otherwise up: running, with no restart, for `stable_ms/0`
  since it started (`up?/3`). This is the ordering barrier that makes a dependency
  (MySQL) usable before the step that consumes it runs.

  Target is `resource_handle["deployment_id"]` (the companion) or `ctx.deployment`
  (the app). On timeout it returns `{:error, {:health_timeout, id}}`, which the runner
  turns into a rollback — matching the "deploy timed out" fail-closed behaviour. A
  container without a healthcheck that stops or restarts after it was seen running fails
  the step at once, with `{:stopped_before_up, id, state}` or `{:restarted_before_up, id}`.

  An app whose previous container lacked its SSO or LAN only check has its route closed. The
  new one has the check, so the route opens once it is ready, before the steps that ask
  whether the app answers.

  Skipped for a container that a move onto a route network found not up before it began
  (`RecordRoutes.wait_for/2`).

  No `compensate/2`: waiting creates nothing to undo.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  require Logger

  alias Homelab.Deployments
  alias Homelab.Deployments.Access
  alias Homelab.Deployments.ReleaseSteps.RecordRoutes
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Services.Reconciler

  @impl true
  def skip?(step, ctx),
    do: RecordRoutes.wait_for(Map.get(ctx, :release), target(step, ctx))

  @impl true
  def run(step, ctx) do
    deadline = System.monotonic_time(:millisecond) + step_timeout_ms(step)
    poll(target(step, ctx), deadline, nil)
  end

  defp target(step, ctx),
    do: Map.get(step.resource_handle, "deployment_id") || ctx.deployment.id

  # A per-step override, because not every wait is waiting for the same thing. The default
  # is sized for "this container should come up"; adoption's wait for a network donor is
  # queued behind ANOTHER service's data copy, which for a media library is minutes to
  # hours. Sharing one global timeout means either that rolls back for no reason or every
  # ordinary healthcheck hangs far too long.
  defp step_timeout_ms(step) do
    case Map.get(step.resource_handle, "timeout_ms") do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> timeout_ms()
    end
  end

  # `seen` is the runs seen since the container was first seen running (`up?/3`), nil
  # until then.
  defp poll(deployment_id, deadline, seen) do
    deployment = Deployments.get_deployment!(deployment_id)
    declares_hc? = SpecBuilder.declares_healthcheck?(Access.effective_health_check(deployment))

    case ready(deployment, declares_hc?, seen) do
      :ready ->
        Reconciler.open_guarded_routes()
        {:ok, %{"healthy" => true, "deployment_id" => deployment_id}}

      {:stopped, state} ->
        {:error, {:stopped_before_up, deployment_id, state}}

      :restarted ->
        {:error, {:restarted_before_up, deployment_id}}

      {:waiting, seen} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:health_timeout, deployment_id}}
        else
          Process.sleep(interval_ms())
          poll(deployment_id, deadline, seen)
        end
    end
  end

  defp ready(%{external_id: nil}, _declares_hc?, seen), do: {:waiting, seen}

  defp ready(%{external_id: external_id}, declares_hc?, seen) do
    case orchestrator().get_service(external_id) do
      {:ok, service} ->
        # `:none` means the driver could not tell us, NOT that the workload is unhealthy.
        # Requiring `:healthy` outright made a declared healthcheck a foot-gun on any
        # driver that cannot report one: the gate never passed, the step timed out after
        # its deadline, and the release rolled back a workload that was up. That was live
        # on Swarm, where health was hardcoded `:none`.
        #
        # Falling back to being up rather than failing keeps the healthcheck meaningful
        # where it IS reported — `:starting` and `:unhealthy` still hold the gate — while
        # an unknown answer degrades to the same signal a workload without a healthcheck
        # gets, which is the strongest thing left that is actually true. The reconciler
        # has made the same trade since before this step existed.
        case {declares_hc?, Map.get(service, :health, :none)} do
          {true, :healthy} -> :ready
          {true, health} when health != :none -> {:waiting, seen}
          _ -> up?(service, seen, DateTime.utc_now())
        end

      _ ->
        {:waiting, seen}
    end
  end

  @doc """
  Whether a workload without a healthcheck (`service`, from the orchestrator's
  `get_service/1`) is up at `now`: running, every run in `seen` (each of its `:runs` seen
  since it was first seen running) still running, and its latest run started
  `stable_ms/0` before `now` or longer.

  Returns `:ready`; `{:waiting, seen}` with the runs to compare the next look against;
  `{:stopped, state}` when it is no longer running after it was seen running; or
  `:restarted` when a run seen is gone, which is how a restart shows.

  A running workload without a start time is not up yet: Docker Engine reports none for
  a container it is about to restart. With `stable_ms/0` at 0 any running workload whose
  runs seen are still running is up, and its start time is not read.
  """
  @spec up?(map(), [term()] | nil, DateTime.t()) ::
          :ready | {:waiting, [term()] | nil} | {:stopped, atom()} | :restarted
  def up?(service, seen, now) do
    state = Map.get(service, :state)
    runs = Map.get(service, :runs, [])

    cond do
      state != :running and seen == nil -> {:waiting, nil}
      state != :running -> {:stopped, state}
      seen != nil and not Enum.all?(seen, &(&1 in runs)) -> :restarted
      ran_long_enough?(Map.get(service, :started_at), now) -> :ready
      true -> {:waiting, Enum.uniq((seen || []) ++ runs)}
    end
  end

  @doc """
  Whether a run that started at `started_at` has lasted `stable_ms/0` at `now`.
  `started_at` is the time the daemon reports, so a daemon whose clock differs from this
  host's shifts the window by the difference.
  """
  @spec ran_long_enough?(DateTime.t() | nil, DateTime.t()) :: boolean()
  def ran_long_enough?(started_at, now) do
    case stable_ms() do
      0 -> true
      window_ms -> started_at != nil and DateTime.diff(now, started_at, :millisecond) >= window_ms
    end
  end

  defp orchestrator, do: Homelab.Config.orchestrator()

  @doc """
  How long a container is given to become ready, unless the step sets its own
  `timeout_ms`. `ContainerReplace.await_proven/2` gives a replacement the same.
  """
  def timeout_ms, do: Application.get_env(:homelab, :await_health_timeout_ms, 120_000)

  @doc """
  How long a container without a healthcheck must have been running, with no restart,
  before it counts as up: on a first deploy here, and on a replace in
  `ContainerReplace.await_proven/2`.
  """
  def stable_ms, do: Application.get_env(:homelab, :await_health_stable_ms, 10_000)

  defp interval_ms, do: Application.get_env(:homelab, :await_health_interval_ms, 3_000)
end
