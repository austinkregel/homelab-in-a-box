defmodule Homelab.Deployments.ReleaseRunner do
  @moduledoc """
  The saga executor for deployment releases — the durable engine that was missing
  alongside the `Release`/`ReleaseStep` data model.

  An Oban job (queue `:releases`) drives one release. Under a held lease it runs
  pending steps in ascending `position`, dispatching each to a registered
  `Homelab.Deployments.ReleaseStep.Handler`. A handler's optional `skip?/2` is
  evaluated first, against the `ReleaseFacts` built for the step's target: a skip
  records the step `:skipped` with its reason rather than running it.

  When no step is left, every deployment a health step saw up is marked `:running`, and
  then the release is: the reconciler takes over from there, and on Docker Swarm it cuts the
  route of a deployment that is not `:running`.

  On a step failure it flips the release to `:rolling_back` and walks the completed
  steps in **descending** position, compensating each, then settles at `:rolled_back`
  (or `:rollback_failed`). A skipped step never enters that walk. A compensation that
  fails is recorded on its step as `:compensation_failed` and ends the walk there; a
  rollback resumed with one on record settles `:rollback_failed` with its reason.

  Durability / crash-resume:

    * The lease (`Releases.acquire_lease/3`) makes a release single-writer. A
      second job for the same release that cannot take the lease `:snooze`s
      rather than double-driving. It is held for the whole time a step runs, not
      just between steps — a step is not interruptible and can run far longer
      than the TTL, so a HEARTBEAT renews it while the handler works (see
      `with_lease_heartbeat/3`). The same heartbeat wraps the whole
      COMPENSATION walk, which can outlast the TTL just as easily. A runner that
      can no longer hold the lease stops the step it is in rather than run on
      without it.
    * On resume the runner first reclaims any step left `:running` by a crashed
      node back to `:pending` so it re-runs from scratch — which is safe because
      handlers are required to be idempotent.
    * All step/release transitions are compare-and-set, so a duplicate or raced
      runner no-ops instead of corrupting state. Every write the runner makes — each
      step and compensation transition, each release status, and a handler's
      mid-step handle or note — is also made only under the lease, so a runner that
      has lost it records nothing for a release another runner now drives, and
      stands down.
    * A release resumed with a failed step rolls back: the step's failure is
      written before the rollback starts, and a run can end between the two.

  Handler registry: `config :homelab, :release_step_handlers, %{type => module}`.
  Unregistered types fall back to `:default`, then to
  `Homelab.Deployments.ReleaseSteps.NoopHandler`, so the engine is fully testable
  before the real Docker step handlers exist.
  """

  use Oban.Worker, queue: :releases, max_attempts: 5

  require Logger
  require OpenTelemetry.Tracer, as: Tracer

  alias Homelab.Backups.Hold
  alias Homelab.CrashReports
  alias Homelab.Deployments
  alias Homelab.Repo

  alias Homelab.Deployments.{
    Access,
    DeployFailure,
    FailedInstall,
    LeaseLostError,
    Release,
    ReleaseFacts,
    Releases,
    ReleaseSteps,
    RouteMoveFailure,
    SpecBuilder
  }

  alias Homelab.Services.{ActivityLog, DockerEventListener, Reconciler}

  # Step types that bring a workload into existence. Their completion is the saga's
  # equivalent of `do_deploy/1`'s one "<app> deployed" entry, and the only per-step
  # success worth an Activity row — logging every step would bury the transitions that
  # matter under health polls and grant reconciliations.
  @workload_steps [
    :dependency_container,
    :app_container,
    :netns_child_container,
    :adopt_container
  ]

  # Steps whose failure is REPORTED but does not roll the release back.
  #
  # The saga's default is fail-closed, and that is right for every step that performs
  # part of the deploy: if it did not happen, the release did not happen. `:verify_public_url`
  # is the exception because it performs nothing — it observes, and what it observes is
  # outside the deploy entirely. A DNS record's TTL at the provider, an ACME order, a
  # resolver's cache: none of them are reasons to undeploy a container that came up
  # correctly, publish nothing, and hand the operator back an empty box.
  #
  # Failing loudly is still the point. The step goes to `:failed` with its reason, so a
  # URL that never came up is on the Releases tab where it belongs; the release simply
  # settles rather than compensating around it.
  #
  # `:remove_previous_stack` runs once every member of a new netns stack is proven, and
  # only clears away the stopped containers it replaced. One it could not remove stays
  # stopped and is named on the failed step; rolling back would take down a stack that
  # is up, in favour of one that may already be partly removed.
  #
  # `:remove_replaced_app` runs once the app that takes another's place is up and has its
  # address. One it could not delete keeps running, and is named on the failed step.
  @advisory_steps [:verify_public_url, :remove_previous_stack, :remove_replaced_app]

  @lease_ttl_seconds 120
  @snooze_seconds 15
  # A third of the TTL, so two beats can be lost to a slow database before the
  # lease is even at risk. Overridable for tests, which cannot wait 40 seconds.
  @lease_heartbeat_ms 40_000
  # How long a step boundary waits for the heartbeat to stand down before killing it.
  @heartbeat_stop_ms 5_000

  # --- Oban entry point -----------------------------------------------------

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"release_id" => release_id}, id: job_id}) do
    run(release_id, owner: "oban-job-#{job_id}")
  end

  @doc "Enqueues a release for execution on the `:releases` queue."
  def enqueue(%Release{id: release_id}) do
    %{"release_id" => release_id} |> new() |> Oban.insert()
  end

  @doc """
  Enqueues a release, downgrading a failed enqueue to a log line. Always `:ok`.

  This is the shape every planner wants, and `{:ok, _job} = enqueue(release)` is the
  shape none of them do. Oban runs on `Homelab.ObanRepo`, a physically separate
  Postgres, so the enqueue can never join the transaction that committed the release —
  by the time it runs, the release row EXISTS. Raising there converts "the job queue
  was briefly unreachable" into a caller who believes the whole deploy failed, while a
  perfectly good `:planning` release sits committed.

  Nothing is lost by not raising: `Reconciler.resume_stuck_releases/0` re-enqueues
  every release with no live lease on its next tick, so the un-enqueued release is
  picked up automatically. The worst case is a delay.

  ## Why the `rescue`, and why it is the load-bearing half

  A `case` on `{:error, reason}` alone did not survive the failure named above.
  `Oban.insert/1` returns `{:error, changeset}` for a CHANGESET failure — a shape this
  function's callers can never actually produce, since the args are built right here.
  A BACKEND failure — the queue's Postgres unreachable, its connection pool exhausted,
  its jobs table missing — RAISES, out of `Engine.insert_job` -> `Repo.transaction`.

  So the only branch that ever fired was the one that could not happen, and the
  unreachable-queue case propagated a `Postgrex.Error` to a caller that had already
  committed a `:planning` release. Both are downgraded now; the guarantee is "always
  `:ok`", and a guarantee with an exception in it is not one.
  """
  def enqueue_or_log(%Release{} = release) do
    case enqueue(release) do
      {:ok, _job} -> :ok
      {:error, reason} -> log_not_enqueued(release, reason)
    end
  rescue
    e -> log_not_enqueued(release, e)
  end

  defp log_not_enqueued(release, reason) do
    Logger.error(
      "[release] #{release.id} planned but not enqueued (#{inspect(reason)}); " <>
        "the reconciler will resume it"
    )

    :ok
  end

  # --- Engine (directly callable, used by Oban and by tests) ----------------

  @doc """
  Drives `release_id` to a terminal state under a lease owned by `:owner`
  (defaults to a node-scoped id). Returns `:ok` on success, `{:snooze, secs}` if
  another owner holds the lease, `{:cancel, reason}` once a failed release has
  been fully rolled back (no Oban retry), or `{:error, reason}` if compensation
  itself failed (Oban retries).
  """
  def run(release_id, opts \\ []) do
    owner = Keyword.get_lazy(opts, :owner, &default_owner/0)

    case Releases.get_release(release_id) do
      nil ->
        {:cancel, :release_not_found}

      %Release{} = release ->
        cond do
          # Includes `:superseded`: a release handed over before its job ever ran has
          # nothing to do, and the successor covers the same ground.
          Release.terminal?(release) ->
            :ok

          # The handover gate. Its own lease being free is not enough — the release this
          # one SUPERSEDED may still have a runner inside a step it cannot be pulled out
          # of, and that runner is about to call `orchestrator.deploy/1` for the same
          # container name. Leases are per-release, so nothing else notices; the outgoing
          # runner drops its lease at its next step boundary (or it expires), and this
          # snooze is what makes the two consecutive rather than concurrent.
          Releases.deployment_leased_elsewhere?(release) ->
            {:snooze, @snooze_seconds}

          true ->
            take_lease_and_drive(release, owner)
        end
    end
  end

  # A backup or a restore has the container stopped while it reads or replaces its files,
  # so a release waits for it to end, as it waits for another release.
  defp take_lease_and_drive(release, owner) do
    take = fn -> Releases.acquire_lease(release, owner, lease_ttl_seconds()) end

    case release |> Releases.deployed_ids() |> Hold.unless_held(take) do
      {:ok, release} -> drive(release, owner)
      :taken -> {:snooze, @snooze_seconds}
      :held -> {:snooze, @snooze_seconds}
    end
  end

  # --- Forward progress -----------------------------------------------------

  # A release resumed while it was already ROLLING BACK. `:rolling_back` is active,
  # not terminal, so the reconciler re-enqueues it and `run/1`'s guard lets it through
  # — and every non-terminal release used to land in `loop/2`, which only asks for the
  # next `:pending` step. So an interrupted rollback was driven FORWARD: it wrote the
  # Domain row, published A records to an external, resolver-cached DNS provider, and
  # attached ingress, all as part of undoing itself. It could not finish either, since
  # `finalize/1`'s CAS excludes `:rolling_back` — the release stayed active forever and
  # `releases_one_active_per_deployment` blocked the deployment's next release.
  #
  # The direction of travel is a property of the release, so it is decided here rather
  # than inside the loop. The original failure reason is on the row.
  defp drive(%Release{status: :rolling_back} = release, owner) do
    with :ok <- reclaim_running_steps(release, owner) do
      Logger.warning(
        "[release] #{release.id} resumed while rolling back; continuing compensation"
      )

      compensate_and_settle(release.id, owner, release.error_message || :interrupted_rollback)
    end
  end

  defp drive(release, owner) do
    with :ok <- reclaim_running_steps(release, owner) do
      case failed_step(release) do
        nil -> drive_forward(release, owner)
        failed -> resume_failed(release, owner, failed)
      end
    end
  end

  # A release resumed with a step that failed. The step's `:failed` is written before the
  # rollback starts (`fail_step/5`, then `roll_back/3`), so a run that raised or died
  # between the two leaves the release `:provisioning` with that step behind it. Driven
  # forward, `next_pending_step/1` skips the failed step and runs the one after it. The
  # failure decides the direction, as it would have in the run that recorded it.
  defp resume_failed(release, owner, failed) do
    Logger.warning(
      "[release] #{release.id} resumed with step #{failed.position} (#{failed.type}) failed; " <>
        "rolling back"
    )

    roll_back(release, owner, failed.reason_message)
  end

  # The first step whose failure rolls the release back. An advisory step's failure does
  # not, and the release carries on past it.
  defp failed_step(release) do
    Enum.find(release.steps, &(&1.status == :failed and not advisory?(&1)))
  end

  defp drive_forward(release, owner) do
    # planning -> provisioning; no-ops cleanly on resume (already provisioning).
    case Releases.transition_release(release, :provisioning, [:planning], lease: owner) do
      {:ok, _} ->
        activity(
          :info,
          "deploy",
          "#{release_label(release)} release started",
          release.deployment_id
        )

        loop(release.id, owner)

      {:noop, _} ->
        loop(release.id, owner)

      {:lease_lost, holder} ->
        lost_lease(release.id, owner, holder, :before_start)
    end
  end

  defp loop(release_id, owner) do
    release = Releases.get_release(release_id)

    cond do
      # Somebody settled this release while we were inside a step — in practice a newer
      # save superseding it. The step boundary is the only place a runner can be stopped,
      # since a handler in flight cannot be interrupted, so the check belongs here rather
      # than at the top of `run/2` alone (which only sees the state before the first step).
      #
      # Stand down WITHOUT compensating. The successor re-plans the same steps against
      # the current configuration and every handler is idempotent, so the right move is to
      # leave the half-built world exactly as it is and let it be converged over.
      # Compensating would undeploy the container the successor is about to re-create.
      # The exception is a netns stack this release has set aside: see `stand_down/2`.
      Release.terminal?(release) ->
        stand_down(release, owner)

      # An operator abandoned a move while its runner was inside a step
      # (`Deployments.abandon_release/2`).
      release.status == :rolling_back ->
        compensate_and_settle(release_id, owner, release.error_message)

      true ->
        continue(release, release_id, owner)
    end
  end

  defp stand_down(release, owner) do
    # Superseded only: an operator who abandons a release has been promised that nothing
    # is stopped, removed or deleted (`Releases.abandon_release/2`).
    if release.status == :superseded and ReleaseSteps.SetAsideStack.open?(release) do
      give_back_stack(release, owner)
    else
      Logger.info(
        "[release] #{release.id} stood down as #{release.status}; #{left_in_place(release)}"
      )
    end

    hand_back_lease(release.id, owner)
    :ok
  end

  # `abandon_release/2` is the only writer of a release's `:failed`.
  defp left_in_place(%Release{status: :superseded}),
    do: "leaving its work in place for the release that replaced it"

  defp left_in_place(%Release{status: :failed}),
    do: "it was abandoned, so its work is left in place and nothing is undone"

  defp left_in_place(%Release{}), do: "leaving its work in place"

  # The one piece of work a successor cannot converge over: a netns stack this release
  # set aside and has not finished replacing. The previous donor and children are
  # stopped and renamed, and only this release's records say how to bring them back, so
  # it does that before handing over, under the lease, while the successor waits on
  # `deployment_leased_elsewhere?/2`. The successor then replaces a running stack.
  defp give_back_stack(release, owner) do
    Logger.info("[release] #{release.id} stood down as #{release.status}; giving its stack back")
    ctx = build_ctx(release, owner)

    # Already settled, as superseded, and giving the stack back is the whole point of
    # this walk, so it runs to the end.
    case compensation_walk(release, owner, ctx, fn -> false end) do
      :ok ->
        activity(
          :info,
          "deploy",
          "#{release_label(release)} release was replaced while its stack was set aside; " <>
            "the previous stack was brought back for the release that replaced it",
          release.deployment_id
        )

      {:lease_lost, holder, moment} ->
        lost_lease(release.id, owner, holder, moment)

      {:error, reason} ->
        Logger.error(
          "[release] #{release.id} could not give its stack back: #{format_error(reason)}"
        )

        activity(
          :error,
          "deploy",
          "#{release_label(release)} release was replaced while its stack was set aside, " <>
            "and the previous stack could not be brought back: #{format_error(reason)}",
          release.deployment_id
        )

        notify_admins_rollback(
          ctx.deployment,
          "Release rollback FAILED",
          "The release for #{deployment_label(ctx.deployment)} was replaced while its stack " <>
            "was set aside, and the previous stack could not be brought back — manual " <>
            "intervention needed: #{format_error(reason)}"
        )
    end
  end

  # Every way a runner leaves a release it has settled, or found settled under it, goes
  # through here. `deployment_leased_elsewhere?/2` holds the deployment's next release in
  # a snooze loop for as long as any other release for it holds a live lease, so a lease
  # kept past the settle turns the next deploy into a wait for the TTL.
  #
  # Scoped to `owner`: a lease that has since been granted to another runner is that
  # runner's to hand back, since it may still be inside a step.
  defp hand_back_lease(release_id, owner) do
    _ = Releases.clear_lease(release_id, owner)
    :ok
  end

  defp continue(release, release_id, owner) do
    case Releases.next_pending_step(release) do
      nil ->
        finalize(release, owner)

      step ->
        # Refresh the lease before each step so long plans don't lose ownership.
        case Releases.acquire_lease(release, owner, lease_ttl_seconds()) do
          :taken ->
            {:snooze, @snooze_seconds}

          {:ok, _release} ->
            case run_step(step, build_ctx(release, owner), release_id, owner) do
              :ok -> loop(release_id, owner)
              {:error, reason} -> rollback(release_id, owner, reason)
              {:lease_lost, holder, moment} -> lost_lease(release_id, owner, holder, moment)
            end
        end
    end
  end

  # The deployments are marked before the release settles: from the moment it is terminal
  # they are the reconciler's, which on Docker Swarm cuts the route of one whose row is not
  # `:running`.
  defp finalize(release, owner) do
    case Releases.renew_lease(release.id, owner, lease_ttl_seconds()) do
      :ok ->
        mark_proven_running(release)
        settle_running(release, owner)

      :lost ->
        lost_lease(release.id, owner, lease_holder(release.id), :before_running)
    end
  end

  # Every deployment a health step of the release saw up, in the container the release gave
  # it. A rollback keeps a container whose predecessor is gone, so that one is marked too;
  # a deployment that got its previous container back has its previous status with it.
  defp mark_proven_running(release) do
    created =
      for %{type: type, resource_handle: %{"deployment_id" => id, "external_id" => container}} <-
            release.steps,
          type in @workload_steps,
          into: %{},
          do: {to_string(id), container}

    for %{type: :await_health, status: status, resource_handle: %{"deployment_id" => id}} <-
          release.steps,
        status in [:completed, :compensated],
        do: mark_running(id, created[to_string(id)])

    :ok
  end

  # A row can say stopped or failed for a container that is up: replacing a Swarm task or
  # an Engine container stops the previous one, and the event listener records that stop.
  # So the orchestrator is asked. One that has gone down since its health step keeps the
  # status it has, which the reconciler takes further.
  defp mark_running(_id, nil), do: :ok

  defp mark_running(id, container) do
    with {:ok, %{external_id: ^container} = deployment} <- Deployments.get_deployment(id),
         [_ | _] = from_states <- running_from(deployment),
         {:ok, _running} <-
           Deployments.transition_status(deployment, :running, from_states,
             container: container,
             error: nil
           ) do
      Phoenix.PubSub.broadcast(
        Homelab.PubSub,
        DockerEventListener.topic(),
        {:deployment_status, deployment.id, :running}
      )
    end
  end

  # The statuses `deployment` may be moved to `:running` from. An orchestrator that cannot
  # be asked leaves the health step's own answer, which says nothing about a container
  # that was recorded as down.
  defp running_from(deployment) do
    case Homelab.Config.orchestrator().get_service(deployment.external_id) do
      {:ok, service} ->
        if up?(deployment, service), do: [:pending, :deploying, :stopped, :failed], else: []

      {:error, :not_found} ->
        []

      {:error, reason} ->
        Logger.warning(
          "[release] deployment #{deployment.id} could not be looked at as its release " <>
            "finished (#{inspect(reason)}); its health step saw it up"
        )

        [:pending, :deploying]
    end
  end

  defp up?(deployment, %{state: :running} = service) do
    not SpecBuilder.declares_healthcheck?(Access.effective_health_check(deployment)) or
      Map.get(service, :health, :none) in [:healthy, :none]
  end

  defp up?(_deployment, _service), do: false

  defp settle_running(release, owner) do
    case Releases.transition_release(release, :running, [:provisioning, :planning], lease: owner) do
      {:ok, _} ->
        activity(:info, "deploy", "#{release_label(release)} deployed", release.deployment_id)
        hand_back_lease(release.id, owner)

      {:noop, _} ->
        hand_back_lease(release.id, owner)

      {:lease_lost, holder} ->
        lost_lease(release.id, owner, holder, :before_running)
    end
  end

  # Every step write here is made under the lease (`transition_step/4`'s `:lease`): only
  # the runner that holds it records anything for a step. Another runner that has taken
  # the lease has put this step back and is running it itself, so a write from this one
  # would land on that run. A refused write comes back as `{:lease_lost, holder, moment}`.
  # A handler's own mid-step write is refused the same way, and raises `LeaseLostError`.
  defp run_step(step, ctx, release_id, owner) do
    case Releases.transition_step(step, :running, [:pending], lease: owner) do
      # Another writer already advanced this step; let the loop re-read.
      {:noop, _step} ->
        :ok

      {:ok, step} ->
        traced_step(step, release_id, fn ->
          dispatch(handler_for(step.type), step, ctx, release_id, owner)
        end)

      {:lease_lost, holder} ->
        {:lease_lost, holder, :before_step}
    end
  end

  # One span per step run, named after the step type, marked as an error when the step
  # ends the run. An advisory step that failed does not: the release goes on without it.
  # A no-op when traces are not exported.
  defp traced_step(step, release_id, run) do
    Tracer.with_span "release.step #{step.type}", %{
      attributes: %{
        "homelab.release.id": release_id,
        "homelab.release.step": to_string(step.type),
        "homelab.release.step_id": step.id
      }
    } do
      result = run.()

      case result do
        :ok -> :ok
        {:error, reason} -> Tracer.set_status(:error, format_error(reason))
        {:lease_lost, _holder, moment} -> Tracer.set_status(:error, "lease lost #{moment}")
      end

      result
    end
  end

  # The rescue covers the whole dispatch: a raise while deciding whether to run is a
  # failed step, not a crashed job. A handler whose own write was refused for want of the
  # lease stopped there, and that is a lost lease, not a failure.
  defp dispatch(handler, step, ctx, release_id, owner) do
    step_ctx = Map.put(ctx, :facts, ReleaseFacts.for_step(step, ctx))

    case skip?(handler, step, step_ctx) do
      {:skip, message} -> skip_step(step, message, owner)
      :run -> execute_step(handler, step, step_ctx, release_id, owner)
    end
  rescue
    e in LeaseLostError -> {:lease_lost, e.holder, :step}
    e -> fail_step(step, ctx, CrashReports.scrub(e), crash_message(e), owner)
  end

  # A skipped step is never compensated: `compensate_step/2` advances from
  # `:completed` only.
  defp skip_step(step, message, owner) do
    case Releases.transition_step(step, :skipped, [:running],
           reason: {"skipped", message},
           lease: owner
         ) do
      {:ok, skipped} ->
        Logger.info("[release] skipped #{skipped.type}: #{message}")
        :ok

      {:noop, _} ->
        :ok

      {:lease_lost, holder} ->
        {:lease_lost, holder, :step_result}
    end
  end

  # `Code.ensure_loaded?/1` first: a handler module not yet loaded exports nothing, and
  # the answer would be "run" for a step that should have declined.
  defp skip?(handler, step, ctx) do
    if Code.ensure_loaded?(handler) and function_exported?(handler, :skip?, 2),
      do: handler.skip?(step, ctx),
      else: :run
  end

  defp execute_step(handler, step, ctx, release_id, owner) do
    case with_lease_heartbeat(release_id, owner, fn -> handler.run(step, ctx) end) do
      {:ok, handle} when is_map(handle) ->
        # Activity entries hang off the compare-and-set, so a resumed or raced runner
        # re-running an idempotent handler writes no second entry.
        case Releases.transition_step(step, :completed, [:running], handle: handle, lease: owner) do
          {:ok, completed} ->
            log_step_completed(completed, ctx)
            :ok

          {:noop, _} ->
            :ok

          {:lease_lost, holder} ->
            {:lease_lost, holder, :step_result}
        end

      {:error, reason} ->
        reason = explain(reason, FailedInstall.install?(ctx.release))
        fail_step(step, ctx, reason, format_error(reason), owner)

      {:lease_lost, holder} ->
        {:lease_lost, holder, :step}
    end
  end

  defp explain(reason, false = _install?), do: DeployFailure.describe(reason) || reason

  # The log has the term the sentence is made of.
  defp explain(reason, true = _install?) do
    Logger.error("[release] an install's step failed: #{format_error(reason)}")
    DeployFailure.describe_install(reason)
  end

  # The lease has gone from this runner: another runner holds it and owns the release now
  # (it re-runs the step, and settles or rolls back the release), or it ran out and was
  # cleared. So this runner records nothing and only says, loudly, where it was pushed
  # out: what it was doing, and the write it did not make.
  defp lost_lease(release_id, owner, holder, moment) do
    {log, entry} = lost_lease_text(moment)

    Logger.error(
      "[release] #{release_id} lost its lease #{log}; #{left_to(holder)}; #{owner} stands down"
    )

    release = Releases.get_release(release_id)

    activity(
      :error,
      "deploy",
      "#{release_label(release)} release lost its lease #{entry}; #{left_to(holder)}",
      release && release.deployment_id
    )

    {:cancel, {:lease_lost, holder}}
  end

  defp left_to(nil), do: "no runner holds the lease now, and the release is left as it is"
  defp left_to(holder), do: "the release was left to the lease's holder (#{inspect(holder)})"

  defp lost_lease_text(:before_step),
    do:
      {"before its next step started; the step was not started",
       "before its next step started; that step was not started"}

  defp lost_lease_text(:step),
    do:
      {"while a step was running; the step was stopped",
       "while a step was running; that step was stopped"}

  defp lost_lease_text(:step_result),
    do:
      {"while a step was running; the step's result was not recorded",
       "while a step was running; that step's result was not recorded"}

  defp lost_lease_text(:before_rollback),
    do:
      {"before rolling back a failed step; the rollback was not started",
       "before rolling back a failed step; the rollback was not started"}

  defp lost_lease_text(:resume),
    do:
      {"as it resumed the release; no step left in flight was put back",
       "as it resumed the release; no step left in flight was put back"}

  defp lost_lease_text(:before_start),
    do:
      {"before the release started; the release was not started",
       "before the release started; the release was not started"}

  defp lost_lease_text(:before_running),
    do:
      {"as its last step finished; the release was not marked running",
       "as its last step finished; the release was not marked running"}

  defp lost_lease_text(:before_compensation),
    do:
      {"before its next compensation started; the compensation was not started",
       "before its next compensation started; that compensation was not started"}

  defp lost_lease_text(:compensation),
    do:
      {"while a compensation was running; the compensation was stopped",
       "while a compensation was running; that compensation was stopped"}

  defp lost_lease_text(:compensation_result),
    do:
      {"while a compensation was running; the compensation's result was not recorded",
       "while a compensation was running; that compensation's result was not recorded"}

  defp lost_lease_text(:stopped_compensation),
    do:
      {"as a compensation was stopped; its failure was not recorded",
       "as a compensation was stopped; its failure was not recorded"}

  defp lost_lease_text(:before_rolled_back),
    do:
      {"as its rollback finished; the release was not marked rolled back",
       "as its rollback finished; the release was not marked rolled back"}

  defp lost_lease_text(:before_rollback_failed),
    do:
      {"as its rollback failed; the release was not marked as a failed rollback",
       "as its rollback failed; the release was not marked as a failed rollback"}

  defp fail_step(step, ctx, reason, message, owner) do
    case Releases.transition_step(step, :failed, [:running],
           reason: {"error", message},
           lease: owner
         ) do
      {:ok, failed} ->
        log_step_failed(failed, ctx, reason)
        advisory_result(step, reason)

      {:noop, _} ->
        advisory_result(step, reason)

      {:lease_lost, holder} ->
        {:lease_lost, holder, :step_result}
    end
  end

  # `:ok` continues the loop, `{:error, _}` rolls the release back. The step is already
  # recorded as failed either way — the choice here is only what the SAGA does about it.
  defp advisory_result(step, reason) do
    if advisory?(step), do: :ok, else: {:error, reason}
  end

  defp advisory?(%{type: type}), do: type in @advisory_steps

  # --- Lease heartbeat ------------------------------------------------------

  # Holds the lease for as long as `fun` runs, and stops `fun` once the lease can no
  # longer be held.
  #
  # The lease used to be refreshed only BETWEEN steps, which silently assumed
  # every step finishes inside the 120s TTL. A backup of GitLab's data dir copies
  # tens of GB and does not, and the consequence was not a stalled release — it was
  # a CORRUPTED one:
  #
  #   1. the lease lapses mid-copy;
  #   2. the reconciler re-enqueues every release whose lease has expired, so a
  #      second Oban job starts (the queue runs 4 at a time, so immediately);
  #   3. it acquires the now-free lease, reclaims the still-`:running` step back to
  #      `:pending`, and runs the SAME step again, concurrently;
  #   4. `FileCopy` begins with `File.rm_rf!` of a dest path derived only from the
  #      release and target — the same path the first runner is still hashing.
  #
  # Which surfaced as the first runner failing on a file it had just written:
  # `could not stream ".../data/reconfigure/1748005528.log": no such file or
  # directory`, rolling the whole adoption back. Renewing while the step runs is
  # what makes a long step safe; nothing downstream had to become concurrency-proof.
  #
  # The same corruption follows from a lease that lapses for any other reason, so a
  # runner never carries on inside a step once it cannot show the lease is still its
  # own. That is why `fun` runs in a process of its own: a step cannot be interrupted
  # from inside, and stopping it the way a crashed node would is the only stop there is.
  # Handlers are already required to survive that, since `reclaim_running_steps/2`
  # re-runs a step a crash left behind.
  #
  # What the runner gets back when the lease fails, instead of `fun`'s result:
  #
  #   * `{:lease_lost, holder}` — the lease is no longer this owner's: another runner
  #     holds it, and has already put the step back to run it itself. The step is
  #     stopped and NOTHING is written for it: a `:failed` here would land on the
  #     holder's run of the step, and compensating would undo the holder's work.
  #   * `{:error, {:lease_renewal_failed, message}}` — renewals kept failing (a pool
  #     timeout, a dropped connection) until the lease was about to run out. One failed
  #     beat is retried on the next, since the beat runs at a third of the TTL; the step
  #     is stopped once no renewal could land before the expiry. The lease is still this
  #     owner's, so the step fails and the release rolls back as for any failure.
  #   * `{:error, {:lease_heartbeat_down, reason}}` — the beat process itself went down.
  #     Nothing renews the lease after that, so the same applies.
  #
  # The beat and the step run in their own processes, so each carries the caller's
  # process-scoped state across explicitly. `$callers` is what `Ecto.Adapters.SQL.Sandbox`
  # and Mox resolve ownership through, and `spawn_monitor` propagates nothing: without
  # it the beat's `renew_lease/3` has no connection owner to borrow in a test, raises
  # `DBConnection.OwnershipError` on its FIRST beat, and the test proves the
  # un-heartbeated path while reporting green. The step also gets the caller's
  # `:docker_client`, which `Homelab.Docker.Client` resolves from the calling process
  # before the configured client. In production both are inert.
  defp with_lease_heartbeat(release_id, owner, fun) do
    callers = [self() | Process.get(:"$callers", [])]
    renewing_at = now_ms()

    case Releases.renew_lease(release_id, owner, lease_ttl_seconds()) do
      :lost ->
        {:lease_lost, lease_holder(release_id)}

      :ok ->
        beat = %{
          release_id: release_id,
          owner: owner,
          runner: self(),
          deadline: lease_deadline(renewing_at)
        }

        {beat_pid, beat_ref} =
          spawn_monitor(fn ->
            Process.put(:"$callers", callers)
            heartbeat_loop(Map.put(beat, :runner_ref, Process.monitor(beat.runner)))
          end)

        {step_pid, step_ref, tag} = start_step(fun, callers)

        await_step(%{
          release_id: release_id,
          beat_pid: beat_pid,
          beat_ref: beat_ref,
          step_pid: step_pid,
          step_ref: step_ref,
          tag: tag
        })
    end
  end

  # Linked so a runner that dies takes its step with it rather than leaving it running
  # under a lease nobody renews. The step reports how `fun` ended instead of crashing, so
  # the link never carries a step failure back to the runner.
  defp start_step(fun, callers) do
    runner = self()
    tag = make_ref()
    docker_client = Process.get(:docker_client)
    # The step's span lives in this process's context; carried over, the Docker calls
    # and queries the step makes are recorded inside it.
    otel_ctx = OpenTelemetry.Ctx.get_current()

    step_pid =
      spawn_link(fn ->
        Process.put(:"$callers", callers)
        if docker_client, do: Process.put(:docker_client, docker_client)
        _ = OpenTelemetry.Ctx.attach(otel_ctx)

        outcome =
          try do
            {:returned, fun.()}
          catch
            kind, reason -> {:raised, kind, reason, __STACKTRACE__}
          end

        send(runner, {tag, outcome})
      end)

    {step_pid, Process.monitor(step_pid), tag}
  end

  defp await_step(%{tag: tag, beat_pid: beat_pid, beat_ref: beat_ref} = run) do
    receive do
      {^tag, outcome} ->
        stop_heartbeat(beat_pid, beat_ref)
        await_down(run.step_pid, run.step_ref)
        step_outcome(outcome)

      {:lease_failed, ^beat_pid, reason} ->
        Process.demonitor(beat_ref, [:flush])
        lease_failed(run, reason)

      {:DOWN, ^beat_ref, :process, ^beat_pid, reason} ->
        lease_failed(run, {:lease_heartbeat_down, reason})
    end
  end

  # A step that raised raises again here, in the runner, so the rescue around the
  # dispatch and the compensation walk see exactly what they would have if it ran inline.
  defp step_outcome({:returned, result}), do: result

  defp step_outcome({:raised, kind, reason, stacktrace}),
    do: :erlang.raise(kind, reason, stacktrace)

  defp lease_failed(run, reason) do
    stop_step(run.step_pid, run.step_ref)

    case {reason, finished_step(run.tag)} do
      {{:lease_lost, holder}, _finished} ->
        {:lease_lost, holder}

      # The step had already returned when the beat gave up. The lease is still this
      # owner's, since the beat gives up before it runs out, so the result stands; the
      # next step boundary takes the lease afresh.
      {_reason, {:ok, outcome}} ->
        step_outcome(outcome)

      {reason, :none} ->
        Logger.error(
          "[release] #{run.release_id} stopped the step in flight: #{format_error(reason)}"
        )

        {:error, reason}
    end
  end

  defp finished_step(tag) do
    receive do
      {^tag, outcome} -> {:ok, outcome}
    after
      0 -> :none
    end
  end

  # The kill is what stops a step that cannot be asked to stop. Unlinked first, so the
  # `:killed` exit does not travel back over the link to the runner.
  defp stop_step(pid, ref) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    await_down(pid, ref)
  end

  defp await_down(pid, ref) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end
  end

  defp lease_holder(release_id) do
    case Releases.get_release(release_id) do
      %Release{lease_owner: holder} -> holder
      nil -> nil
    end
  end

  # The last moment a renewal can be relied on to land before the lease runs out.
  # `renew_lease/3` writes `utc_now() + ttl` with `utc_now()` truncated to the second, so
  # the expiry it wrote can fall up to a second before `renewing_at + ttl`.
  defp lease_deadline(renewing_at), do: renewing_at + lease_ttl_seconds() * 1_000 - 1_000

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Asks the beat to finish and waits for it, rather than killing it outright.
  #
  # This fires at every step boundary and at the end of every compensation walk, on a
  # process that may be inside its `renew_lease/3` UPDATE. `Process.exit(pid, :kill)` is
  # untrappable, so it lands mid-query — abandoning a checked-out pooled connection to be
  # reclaimed by the pool's own monitor rather than returned. The loop parks in `receive`
  # between beats, so `:stop` is answered as soon as the beat in flight (if any) finishes.
  #
  # The kill stays as the backstop for a beat wedged on a database that is not answering:
  # by this point the step it was protecting is done.
  #
  # A `{:lease_failed, _, _}` the beat sent before it saw `:stop` is dropped with it: the
  # step it was about has already returned.
  defp stop_heartbeat(pid, ref) do
    send(pid, :stop)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      @heartbeat_stop_ms ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
    end

    receive do
      {:lease_failed, ^pid, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  # `receive`, not `Process.sleep/1`, so the wait between beats is interruptible. The
  # runner is watched as well, so a runner that dies does not leave its beat holding the
  # release open for good.
  defp heartbeat_loop(%{runner: runner, runner_ref: runner_ref} = beat) do
    receive do
      :stop -> :ok
      {:DOWN, ^runner_ref, :process, ^runner, _reason} -> :ok
    after
      heartbeat_ms() -> beat(beat)
    end
  end

  defp beat(beat) do
    renewing_at = now_ms()

    case renew(beat) do
      :ok ->
        heartbeat_loop(%{beat | deadline: lease_deadline(renewing_at)})

      :lost ->
        send(beat.runner, {:lease_failed, self(), {:lease_lost, lease_holder(beat.release_id)}})

      {:failed, message} ->
        if now_ms() + heartbeat_ms() >= beat.deadline do
          send(beat.runner, {:lease_failed, self(), {:lease_renewal_failed, message}})
        else
          Logger.warning(
            "[release] #{beat.release_id} could not renew its lease (#{message}); " <>
              "retrying on the next beat, before the lease runs out"
          )

          heartbeat_loop(beat)
        end
    end
  end

  # A renewal the database refuses — a pool or queue timeout, a dropped connection — is
  # a renewal that did not happen, and `beat/1` decides whether there is time for another.
  defp renew(beat) do
    Releases.renew_lease(beat.release_id, beat.owner, lease_ttl_seconds())
  rescue
    e -> {:failed, Exception.message(e)}
  end

  defp heartbeat_ms do
    Application.get_env(:homelab, :release_lease_heartbeat_ms, @lease_heartbeat_ms)
  end

  # Overridable so a test can prove the renewal outlives the TTL without sitting
  # there for two minutes.
  defp lease_ttl_seconds do
    Application.get_env(:homelab, :release_lease_ttl_seconds, @lease_ttl_seconds)
  end

  # --- Rollback / compensation ----------------------------------------------

  # A release settled while its step was in flight — abandoned by an operator, or
  # superseded by a newer save — is stood down rather than rolled back when that step
  # fails, the same as `loop/2` does when it succeeds. Abandoning promises that nothing
  # this release did is undone, and a successor converges over a superseded release's
  # work; compensating would break both.
  defp rollback(release_id, owner, reason) do
    release = Releases.get_release(release_id)

    cond do
      Release.terminal?(release) ->
        stand_down(release, owner)

      # Abandoned while the step that failed was running: that is why it is undone.
      release.status == :rolling_back ->
        compensate_and_settle(release_id, owner, release.error_message)

      true ->
        roll_back(release, owner, reason)
    end
  end

  # The lease is taken before anything is written. A step can return after another
  # runner has taken the lease (the beat that would have noticed had not run yet), and
  # that runner owns the release now: flipping it to `:rolling_back` and compensating
  # would undo the holder's work, so this runner writes nothing and stands down.
  defp roll_back(release, owner, reason) do
    case Releases.acquire_lease(release, owner, lease_ttl_seconds()) do
      {:ok, release} -> start_rollback(release, owner, reason)
      :taken -> lost_lease(release.id, owner, lease_holder(release.id), :before_rollback)
    end
  end

  defp start_rollback(release, owner, reason) do
    release_id = release.id
    Logger.warning("[release] #{release_id} failed (#{format_error(reason)}); rolling back")

    case Releases.transition_release(release, :rolling_back, [:planning, :provisioning],
           error: format_error(reason),
           lease: owner
         ) do
      {:ok, _} ->
        activity(
          :error,
          "deploy",
          "#{release_label(release)} release failed, rolling back: #{format_error(reason)}",
          release.deployment_id
        )

        compensate_and_settle(release_id, owner, reason)

      {:noop, _} ->
        compensate_and_settle(release_id, owner, reason)

      {:lease_lost, holder} ->
        lost_lease(release_id, owner, holder, :before_rollback)
    end
  end

  # The compensation walk and the settle after it, shared by a fresh rollback and by one
  # resumed mid-flight (`drive/2`). Assumes the release is already `:rolling_back`, and
  # that the caller has just taken the lease (`run/2` or `roll_back/3`); the renewal
  # `with_lease_heartbeat/3` makes before the walk confirms it is still this owner's.
  defp compensate_and_settle(release_id, owner, reason) do
    release = Releases.get_release(release_id)
    ctx = build_ctx(release, owner)

    # The WHOLE walk under a heartbeat, not just the acquire at the top.
    #
    # The forward path renews while a handler runs; compensation took the lease once
    # here and then ran unheartbeated under a 120s TTL. A rollback undeploying several
    # containers — each a stop with the daemon's stop timeout, a force-rm and a network
    # prune — exceeds that, at which point `list_resumable_releases/0` hands the release
    # to a second runner while this one is still compensating. Two runners compensating
    # one release is exactly the state the lease exists to prevent; the compare-and-set
    # transitions keep it from corrupting the ROW, but nothing makes the handlers' side
    # effects safe to run twice concurrently (`FileCopy`'s `File.rm_rf!` is the standing
    # example on the forward path).
    #
    # Wrapped around the walk rather than around each `handler.compensate/2`, because
    # the gap being closed is the elapsed time of the walk, and the transitions BETWEEN
    # steps are inside it too. Same rules as the forward path: a walk whose lease cannot
    # be renewed is stopped and the rollback settles as failed, and a walk whose lease
    # another runner holds is stopped and left to that runner.
    #
    # A release abandoned while it rolls back is settled under the walk, the same way one
    # settled under a forward step is: the compensation in flight finishes, no further
    # step is compensated, and the runner stands down. Abandoning promises that nothing
    # this release did is undone.
    settled? = fn -> Release.terminal?(Releases.get_release(release_id)) end
    walked = compensation_walk(release, owner, ctx, settled?)

    # An app can be back in a container, or on a Swarm spec, without the check it is to have.
    Reconciler.close_unguarded_routes()

    case walked do
      {:lease_lost, holder, moment} ->
        lost_lease(release_id, owner, holder, moment)

      :settled ->
        stand_down(Releases.get_release(release_id), owner)

      :ok ->
        release = Releases.get_release(release_id)

        cond do
          FailedInstall.install?(release) ->
            settle_undone_install(release, owner, ctx, reason)

          Deployments.route_move?(release) ->
            settle_failed_move(release, owner, ctx, format_error(reason))

          true ->
            settle_rolled_back(release, owner, ctx, rolled_back_text(ctx, format_error(reason)))
        end

      {:error, comp_reason} ->
        Logger.error("[release] #{release_id} rollback FAILED: #{format_error(comp_reason)}")
        settle_rollback_failed(Releases.get_release(release_id), owner, ctx, comp_reason)
    end
  end

  # Watching the containers that were put back takes a while, and nothing else may act on
  # them meanwhile.
  defp settle_failed_move(release, owner, ctx, why) do
    case with_lease_heartbeat(release.id, owner, fn ->
           {:ok, RouteMoveFailure.describe(release, why)}
         end) do
      {:ok, text} ->
        settle_rolled_back(release, owner, ctx, text)

      {:lease_lost, holder} ->
        lost_lease(release.id, owner, holder, :before_rolled_back)

      {:error, _lease_not_held} ->
        settle_rolled_back(release, owner, ctx, RouteMoveFailure.unknown(release, why))
    end
  end

  defp rolled_back_text(ctx, why) do
    %{
      title: "Release rolled back",
      reason: why,
      notice:
        "The release for #{deployment_label(ctx.deployment)} failed and was rolled back: #{why}"
    }
  end

  defp settle_rolled_back(release, owner, ctx, text) do
    mark_proven_running(release)

    case Releases.transition_release(release, :rolled_back, [:rolling_back],
           error: text.reason,
           lease: owner
         ) do
      {:ok, _} ->
        activity(
          :error,
          "deploy",
          "#{release_label(release)} release rolled back",
          release.deployment_id
        )

        hand_back_lease(release.id, owner)

        notify_admins_rollback(ctx.deployment, text.title, text.notice)
        {:cancel, {:rolled_back, text.reason}}

      # Settled by someone else after the last compensation: it was not rolled back,
      # so nothing says it was.
      {:noop, settled} ->
        stand_down(settled, owner)

      {:lease_lost, holder} ->
        lost_lease(release.id, owner, holder, :before_rolled_back)
    end
  end

  # The release goes with the apps, so the reason is kept in the activity history and the
  # notification.
  defp settle_undone_install(release, owner, ctx, reason) do
    ids = Releases.deployed_ids(release)
    label = deployment_label(Repo.preload(ctx.deployment, :app_template))

    {:ok, settled} =
      Repo.transaction(fn ->
        settled =
          Releases.transition_release(release, :rolled_back, [:rolling_back], lease: owner)

        with {:ok, _} <- settled, do: FailedInstall.delete_apps!(release)
        settled
      end)

    case settled do
      {:ok, _} ->
        text =
          "#{label} was not installed, and its apps and volumes were removed: " <>
            format_error(reason)

        activity(:error, "deploy", text, release.deployment_id, stack_of(release))
        notify_admins_rollback(nil, "Install failed", text)
        FailedInstall.announce(ids, text)
        {:cancel, {:rolled_back, format_error(reason)}}

      {:noop, settled} ->
        stand_down(settled, owner)

      {:lease_lost, holder} ->
        lost_lease(release.id, owner, holder, :before_rolled_back)
    end
  end

  # `CuratedStack.last_failure/1` finds the entry by it.
  defp stack_of(%{plan: %{"stack" => source}}), do: %{stack: source}
  defp stack_of(_release), do: %{}

  defp settle_rollback_failed(release, owner, ctx, comp_reason) do
    said =
      if FailedInstall.install?(release),
        do: DeployFailure.describe_install(comp_reason),
        else: format_error(comp_reason)

    case Releases.transition_release(release, :rollback_failed, [:rolling_back],
           error: said,
           lease: owner
         ) do
      {:lease_lost, holder} ->
        lost_lease(release.id, owner, holder, :before_rollback_failed)

      written ->
        if match?({:ok, _}, written) do
          activity(
            :error,
            "deploy",
            "#{release_label(release)} rollback FAILED: #{format_error(comp_reason)}",
            release.deployment_id
          )
        end

        hand_back_lease(release.id, owner)

        notify_admins_rollback(
          ctx.deployment,
          "Release rollback FAILED",
          "The release for #{deployment_label(ctx.deployment)} failed AND its rollback failed — manual intervention needed: #{format_error(comp_reason)}"
        )

        {:error, {:rollback_failed, comp_reason}}
    end
  end

  # Surfaces a stuck/rolled-back release to admins via the notification bell.
  defp notify_admins_rollback(deployment, title, body) do
    link = deployment && "/deployments/#{deployment.id}"

    for admin <- Homelab.Accounts.list_admins() do
      Homelab.Notifications.create(%{
        user_id: admin.id,
        title: title,
        body: body,
        severity: "error",
        link: link
      })
    end

    :ok
  rescue
    _ -> :ok
  end

  defp deployment_label(nil), do: "a deployment"

  defp deployment_label(%{app_template: %{name: name}}) when is_binary(name), do: name
  defp deployment_label(%{id: id}), do: "deployment ##{id}"

  # --- Activity log ---------------------------------------------------------
  #
  # The saga wrote nothing to the Activity page. `do_deploy/1` logged an info on a
  # successful deploy and an error on either failure, so every deployment made through
  # the imperative path had a history and every deployment made through a release had
  # none — greenfield, adoption, netns and redeploy alike.
  #
  # This lives in the runner rather than in the handlers for two reasons: the entries
  # are release TRANSITIONS, not resources (nothing about a log line is compensatable,
  # and a step per entry would double every plan), and the runner is the one place that
  # sees every saga path, so nothing has to be remembered when a new planner is added.

  # Which deployment an entry files under. A step names its own target in
  # `resource_handle["deployment_id"]` — so a companion's failure files under the
  # COMPANION, which is what the Activity page filters on; a release-level entry files
  # under the release's app.
  defp step_deployment_id(step, ctx) do
    Map.get(step.resource_handle || %{}, "deployment_id") ||
      (ctx.release && ctx.release.deployment_id) ||
      (ctx.deployment && ctx.deployment.id)
  end

  defp log_step_completed(%{type: type} = step, ctx) when type in @workload_steps do
    id = step_deployment_id(step, ctx)
    activity(:info, "deploy", "#{label_for(id)} deployed", id)
  end

  defp log_step_completed(_step, _ctx), do: :ok

  # `:warn` for an advisory step, because the deploy did not fail — the release goes on
  # to `:running` and the container is serving. Filing it as an error would put a red row
  # on the Activity page for every deployment whose certificate was still being issued.
  defp log_step_failed(%{type: type} = step, ctx, reason) when type in @advisory_steps do
    id = step_deployment_id(step, ctx)

    activity(
      :warn,
      "deploy",
      "#{label_for(id)} #{step.type} did not pass: #{format_error(reason)}",
      id
    )
  end

  defp log_step_failed(step, ctx, reason) do
    id = step_deployment_id(step, ctx)

    activity(
      :error,
      "deploy",
      "#{label_for(id)} #{step.type} failed: #{format_error(reason)}",
      id
    )
  end

  defp release_label(release), do: label_for(release && release.deployment_id)

  defp label_for(nil), do: deployment_label(nil)

  defp label_for(deployment_id) do
    case Homelab.Deployments.get_deployment(deployment_id) do
      {:ok, deployment} -> deployment_label(deployment)
      _ -> deployment_label(%{id: deployment_id})
    end
  end

  # Best-effort, always. An Activity write must never be the thing that fails a
  # release or a rollback.
  defp activity(level, source, message, deployment_id, more \\ %{}) do
    metadata = if deployment_id, do: %{deployment_id: deployment_id}, else: %{}
    apply(ActivityLog, level, [source, message, Map.merge(metadata, more)])
    :ok
  rescue
    _ -> :ok
  end

  # The release's completed steps, compensated in descending position under the lease.
  # `settled?` is asked before each step; once it answers true the walk ends there with
  # `:settled`, leaving the rest as they are.
  #
  # The walk ends at the first compensation that fails, and so does a walk resumed after
  # one: a step already `:compensation_failed` is that failure, recorded by an earlier
  # runner that lost its lease or died before it settled the release. The resumed walk
  # ends on it as the earlier one did, with the reason recorded on the step, and
  # compensates nothing below it.
  #
  # A walk stopped because its lease could not be held is killed inside a compensation,
  # which leaves that step `:compensating` with nothing left to move it on: the release
  # settles and is never resumed, so `reclaim_running_steps/2` never sees it either. It is
  # failed here with the reason the walk was stopped. A walk that ended on a compensation's
  # own failure has already failed that step, and the compare-and-set finds nothing.
  #
  # Every step write in the walk is made under the lease, as on the forward path: a
  # runner that has lost it compensates no further step and records nothing, and the walk
  # ends `{:lease_lost, holder, moment}`.
  defp compensation_walk(release, owner, ctx, settled?) do
    case failed_compensation(release) do
      %{reason_message: reason} -> {:error, reason}
      nil -> walk_completed_steps(release, owner, ctx, settled?)
    end
  end

  defp walk_completed_steps(release, owner, ctx, settled?) do
    case with_lease_heartbeat(release.id, owner, fn -> undo(release, owner, ctx, settled?) end) do
      {:error, reason} = error -> fail_compensating_steps(release.id, owner, reason, error)
      {:lease_lost, holder} -> {:lease_lost, holder, :compensation}
      other -> other
    end
  end

  defp undo(release, owner, ctx, settled?) do
    with :ok <- compensate_all(Releases.completed_steps_desc(release), ctx, owner, settled?) do
      if settled?.(), do: :settled, else: undo_install(release)
    end
  end

  defp undo_install(release) do
    with :ok <- FailedInstall.delete_dns_records(release),
         :ok <- FailedInstall.delete_volumes(release),
         do: FailedInstall.delete_networks(release)
  end

  # The highest-positioned, which is the one the walk reached first.
  defp failed_compensation(release) do
    release
    |> Repo.preload(:steps)
    |> Map.fetch!(:steps)
    |> Enum.filter(&(&1.status == :compensation_failed))
    |> Enum.max_by(& &1.position, fn -> nil end)
  end

  defp fail_compensating_steps(release_id, owner, reason, error) do
    Releases.get_release(release_id).steps
    |> Enum.filter(&(&1.status == :compensating))
    |> Enum.reduce_while(error, fn step, error ->
      case Releases.transition_step(step, :compensation_failed, [:compensating],
             reason: {"error", format_error(reason)},
             lease: owner
           ) do
        {:lease_lost, holder} -> {:halt, {:lease_lost, holder, :stopped_compensation}}
        _written -> {:cont, error}
      end
    end)
  end

  defp compensate_all(steps, ctx, owner, settled?) do
    Enum.reduce_while(steps, :ok, fn step, _acc ->
      if settled?.(), do: {:halt, :settled}, else: walk_on(compensate_step(step, ctx, owner))
    end)
  end

  defp walk_on(:ok), do: {:cont, :ok}
  defp walk_on({:error, _} = err), do: {:halt, err}
  defp walk_on({:lease_lost, _holder, _moment} = lost), do: {:halt, lost}

  defp compensate_step(step, ctx, owner) do
    case Releases.transition_step(step, :compensating, [:completed], lease: owner) do
      {:noop, _step} ->
        :ok

      {:lease_lost, holder} ->
        {:lease_lost, holder, :before_compensation}

      {:ok, step} ->
        case run_compensation(handler_for(step.type), step, ctx) do
          :ok ->
            record_compensation(step, :compensated, [], owner, :ok)

          {:error, reason, message} ->
            record_compensation(
              step,
              :compensation_failed,
              [reason: {"error", message}],
              owner,
              {:error, reason}
            )
        end
    end
  end

  defp run_compensation(handler, step, ctx) do
    case apply_compensate(handler, step, ctx) do
      :ok -> :ok
      {:error, reason} -> {:error, reason, format_error(reason)}
    end
  rescue
    e -> {:error, CrashReports.scrub(e), crash_message(e)}
  end

  # The compensation's outcome is the walk's only while its record is written: once the
  # lease has moved, the holder re-compensates this step itself.
  defp record_compensation(step, to, opts, owner, outcome) do
    case Releases.transition_step(step, to, [:compensating], [{:lease, owner} | opts]) do
      {:lease_lost, holder} -> {:lease_lost, holder, :compensation_result}
      _written -> outcome
    end
  end

  defp apply_compensate(handler, step, ctx) do
    if function_exported?(handler, :compensate, 2) do
      handler.compensate(step, ctx)
    else
      :ok
    end
  end

  # --- Helpers --------------------------------------------------------------

  # A step left mid-flight by a crashed node is put back where the walk that owns it
  # will pick it up again. Idempotent handlers — required of every handler — make both
  # re-runs safe.
  #
  #   * `:running` -> `:pending`, so the forward loop re-runs it.
  #   * `:compensating` -> `:completed`, so the compensation walk re-compensates it.
  #     `completed_steps_desc/1` is what that walk selects on, so a step abandoned
  #     mid-compensation was invisible to it and its side effect stayed live for good
  #     — an attached ingress, a published A record — while the release still settled
  #     `:rolled_back` and reported the world clean.
  #
  # Under the lease: a step `:running` or `:compensating` under another runner that holds
  # it is that runner's step in flight, not one a crash left behind. Returns `:ok`, or the
  # stand-down once the lease has moved.
  defp reclaim_running_steps(release, owner) do
    release = Repo.preload(release, :steps)

    release.steps
    |> Enum.flat_map(&reclaim_to/1)
    |> Enum.reduce_while(:ok, fn {step, to, from}, :ok ->
      case Releases.transition_step(step, to, [from], lease: owner) do
        {:lease_lost, holder} -> {:halt, lost_lease(release.id, owner, holder, :resume)}
        _written -> {:cont, :ok}
      end
    end)
  end

  defp reclaim_to(%{status: :running} = step), do: [{step, :pending, :running}]
  defp reclaim_to(%{status: :compensating} = step), do: [{step, :completed, :compensating}]
  defp reclaim_to(_step), do: []

  # `lease_owner` is what a handler's mid-step writes are made under
  # (`Releases.record_step_handle/3`, `Releases.record_step_note/3`).
  defp build_ctx(release, owner) do
    release = Repo.preload(release, :deployment)
    %{release: release, deployment: release.deployment, lease_owner: owner}
  end

  defp handler_for(type) do
    registry = Application.get_env(:homelab, :release_step_handlers, %{})

    Map.get(registry, type) || Map.get(registry, :default) || ReleaseSteps.NoopHandler
  end

  defp default_owner, do: "release-runner:#{node()}"

  # What a step raised is saved with it and shown on the page, and the step may have been
  # holding the environment of the deployment.
  defp crash_message(exception), do: exception |> CrashReports.scrub() |> Exception.message()

  defp format_error(reason), do: DeployFailure.text(reason)
end
