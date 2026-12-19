defmodule Homelab.Deployments.Releases do
  @moduledoc """
  Context for deployment releases: building the ordered plan, guarded state-machine
  transitions (compare-and-set, mirroring `Deployments.transition_status/4`), the
  in-flight lease, and per-deployment generate-once secrets.
  """

  import Ecto.Query

  alias Homelab.Repo
  alias Homelab.Crypto
  alias Homelab.Deployments.{Deployment, Release, ReleaseStep, DeploymentSecret, LeaseLostError}

  @default_lease_seconds 120

  # --- PubSub ---------------------------------------------------------------

  @doc "Global releases topic — every release transition is broadcast here."
  def topic, do: "releases"

  @doc "Per-deployment releases topic; the deployment detail view subscribes here."
  def topic(deployment_id), do: "releases:deployment:#{deployment_id}"

  # Sent on the topic of every deployment the release deploys, so each one's page follows
  # it. The message names the deployment the release is anchored on.
  defp broadcast_release_updated(%Release{} = release) do
    msg = {:release_updated, release.deployment_id}
    Phoenix.PubSub.broadcast(Homelab.PubSub, topic(), msg)

    for id <- deployment_ids(release),
        do: Phoenix.PubSub.broadcast(Homelab.PubSub, topic(id), msg)

    :ok
  end

  defp deployment_ids(%Release{deployment_id: anchor_id, steps: steps}) do
    named = Enum.flat_map(steps, &handle_id((&1.resource_handle || %{})["deployment_id"]))
    Enum.uniq([anchor_id | named])
  end

  # --- Planning -------------------------------------------------------------

  @doc """
  Creates a `Release` (status `:planning`) for `deployment` plus its ordered
  steps. `step_specs` is an ordered list of maps, each at least `%{type: t}` and
  optionally `:resource_handle`; positions are assigned 1..n in list order.
  """
  def plan_release(%Deployment{} = deployment, step_specs, opts \\ []) when is_list(step_specs) do
    Repo.transaction(fn ->
      release =
        %Release{}
        |> Release.changeset(%{
          tenant_id: deployment.tenant_id,
          app_template_id: deployment.app_template_id,
          deployment_id: deployment.id,
          plan: Keyword.get(opts, :plan, %{})
        })
        |> Repo.insert()
        |> unwrap()

      step_specs
      |> Enum.with_index(1)
      |> Enum.each(fn {spec, position} ->
        %ReleaseStep{}
        |> ReleaseStep.changeset(Map.merge(%{release_id: release.id, position: position}, spec))
        |> Repo.insert()
        |> unwrap()
      end)

      get_release!(release.id)
    end)
  end

  defp unwrap({:ok, record}), do: record
  defp unwrap({:error, changeset}), do: Repo.rollback(changeset)

  # --- Queries --------------------------------------------------------------

  def get_release!(id), do: Release |> Repo.get!(id) |> Repo.preload(:steps)
  def get_release(id), do: Release |> Repo.get(id) |> preload_steps()

  @doc """
  The most recent releases that deployed a deployment (newest first), steps preloaded:
  its own, and those of another deployment that deployed it along the way. The second
  kind is how a container in a shared network, or a datastore behind an app, is deployed.
  """
  def list_releases_for_deployment(deployment_id, limit \\ 5) do
    Release
    |> where(^deploys(deployment_id))
    |> order_by([r], desc: r.inserted_at, desc: r.id)
    |> limit(^limit)
    |> Repo.all()
    |> Repo.preload(:steps)
  end

  # Whether a release deploys `deployment_id`: it is anchored on it, or one of its steps
  # names it in `resource_handle["deployment_id"]`.
  defp deploys(deployment_id) do
    naming_steps =
      from s in ReleaseStep,
        where: fragment("?->>'deployment_id' = ?", s.resource_handle, ^to_string(deployment_id)),
        select: s.release_id

    dynamic([r], r.deployment_id == ^deployment_id or r.id in subquery(naming_steps))
  end

  @doc """
  The latest release that governs a deployment's lifecycle — whether the
  deployment is the release's app (`deployment_id`) or one of its companions
  (referenced by a step's `resource_handle["deployment_id"]`).

  Companion deployments (a datastore behind an app, say) have no release of
  their own; their provisioning lives on the app's release. This resolves that
  release from either end so every deployment can surface its real state.
  """
  def driving_release(deployment_id),
    do: deployment_id |> list_releases_for_deployment(1) |> List.first()

  @doc "The single active (non-terminal) release for a deployment, if any."
  def get_active_release(deployment_id) do
    Release
    |> where([r], r.deployment_id == ^deployment_id and r.status in ^Release.active_statuses())
    |> Repo.one()
    |> preload_steps()
  end

  @doc """
  Any active release that DRIVES `deployment_id` — as its own app, or as a companion
  named by a step's `resource_handle["deployment_id"]`. Nil if the deployment is free.

  `get_active_release/1` answers only the first half, and so does the
  `releases_one_active_per_deployment` unique index: both key on
  `releases.deployment_id`, which a companion never occupies. Nothing therefore stopped
  two sagas from provisioning one deployment — the everyday "deploy the VPN donor, then
  deploy an app behind it before the donor's release has finished" shape. Both would
  call `orchestrator.deploy` for it, both would write its `external_id`, and a rollback
  of either would undeploy the container the other had just created.

  `driving_release/1` asks a similar question for display and returns the LATEST release
  whatever its status; this one is a guard and returns only an in-flight one.
  """
  def active_release_driving(deployment_id) do
    Release
    |> where([r], r.status in ^Release.active_statuses())
    |> where(^deploys(deployment_id))
    |> order_by([r], desc: r.inserted_at, desc: r.id)
    |> limit(1)
    |> Repo.one()
  end

  @doc "The lowest-position step still `:pending`, or nil."
  def next_pending_step(%Release{} = release) do
    release
    |> ensure_steps()
    |> Map.fetch!(:steps)
    |> Enum.filter(&(&1.status == :pending))
    |> Enum.min_by(& &1.position, fn -> nil end)
  end

  @doc "Completed steps in reverse execution order — the compensation order."
  def completed_steps_desc(%Release{} = release) do
    release
    |> ensure_steps()
    |> Map.fetch!(:steps)
    |> Enum.filter(&(&1.status == :completed))
    |> Enum.sort_by(& &1.position, :desc)
  end

  @doc """
  Deployment ids that currently have a release holding a *live* lease — i.e. a
  legitimately in-flight provisioning. The reconciler skips these so it never
  fights (times out / orphan-sweeps) a deployment a release owns.

  "Owns" means every deployment the release touches, not just the one it is anchored
  on: the anchor plus every deployment named by a step's `resource_handle`, which is
  the same union `active_release_driving/1` guards with.

  Selecting only `releases.deployment_id` made this set disagree with that guard, and
  the disagreement had teeth on exactly the release that touches the most rows. A netns
  stack release is anchored on the DONOR and drives its children through
  `:netns_child_container` steps, so the children, mid-saga, were absent from the lease
  set and visible to every sweep. The
  loop that came out of it: the release re-creates the donor, each child's recorded
  `netns_parent_external_id` still names the old container, `sweep_stale_netns/1` sees
  children it believes nothing owns, and re-drives the stack — superseding the release
  that was three steps into fixing them. The successor then does the same thing, so a
  Gluetun stack never got past its donor's health gate.
  """
  def leased_deployment_ids(now \\ utc_now()) do
    live = dynamic([r], r.status in ^Release.active_statuses() and ^lease_live(now))

    anchors =
      Release
      |> where(^live)
      |> select([r], r.deployment_id)
      |> Repo.all()

    companions =
      Release
      |> join(:inner, [r], s in assoc(r, :steps))
      |> where(^live)
      |> select([r, s], fragment("?->>'deployment_id'", s.resource_handle))
      |> Repo.all()
      |> Enum.flat_map(&handle_id/1)

    MapSet.new(anchors ++ companions)
  end

  @doc "Every deployment `release` deploys: its own, and each one a step of it names."
  def deployed_ids(%Release{deployment_id: anchor_id} = release) do
    named =
      release
      |> ensure_steps()
      |> Map.fetch!(:steps)
      |> Enum.flat_map(&handle_id((&1.resource_handle || %{})["deployment_id"]))

    Enum.uniq([anchor_id | named])
  end

  # Handles are written with `to_string(id)`, so they come back as text and have to be
  # cast to match the integer ids every caller holds. Parsed here rather than in SQL:
  # a `::bigint` cast raises on the whole query if any handle ever carries something
  # else, and a lease set is the wrong place to be strict.
  defp handle_id(nil), do: []

  defp handle_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} -> [id]
      _ -> []
    end
  end

  defp handle_id(value) when is_integer(value), do: [value]
  defp handle_id(_value), do: []

  @doc """
  Active releases whose lease has expired (or was never set) — candidates for the
  reconciler to resume or escalate.
  """
  def list_resumable_releases(now \\ utc_now()) do
    Release
    |> where([r], r.status in ^Release.active_statuses())
    |> where(^lease_run_out(now))
    |> Repo.all()
    |> Enum.map(&preload_steps/1)
  end

  # --- Guarded transitions --------------------------------------------------

  @doc """
  Compare-and-set the release status. Returns `{:ok, release}` if applied or
  `{:noop, release}` if another writer already advanced it. `opts` may carry
  `:error`, and `:lease_owner`/`:lease_expires_at` (pass `nil` to clear).

  With `lease: owner`, the transition is written only while `owner` holds the release's
  lease, and returns `{:lease_lost, holder}` otherwise, as `transition_step/4` does.
  """
  def transition_release(%Release{id: id}, to, from_states, opts \\ [])
      when is_atom(to) and is_list(from_states) do
    write = fn -> update_release(id, to, from_states, opts) end

    case Keyword.fetch(opts, :lease) do
      {:ok, owner} -> id |> under_lease(owner, write) |> transitioned(&release_transitioned/1)
      :error -> release_transitioned(write.())
    end
  end

  defp update_release(id, to, from_states, opts) do
    set =
      [status: to, updated_at: naive_now()]
      |> put_kw(:error_message, Keyword.get(opts, :error))
      |> put_fetch(:lease_owner, Keyword.fetch(opts, :lease_owner))
      |> put_fetch(:lease_expires_at, Keyword.fetch(opts, :lease_expires_at))

    {count, _} =
      Release
      |> where([r], r.id == ^id and r.status in ^from_states)
      |> Repo.update_all(set: set)

    {count, id}
  end

  defp release_transitioned({count, id}) do
    release = get_release!(id)

    if count == 1 do
      broadcast_release_updated(release)
      emit_finished(release)
      {:ok, release}
    else
      {:noop, release}
    end
  end

  # `[:homelab, :release, :finished]`, once per release, when the compare-and-set that
  # moved it into a terminal status is the one that applied.
  defp emit_finished(%Release{} = release) do
    if Release.terminal?(release) do
      :telemetry.execute([:homelab, :release, :finished], %{count: 1}, %{
        status: release.status,
        release_id: release.id,
        deployment_id: release.deployment_id
      })
    end

    :ok
  end

  @doc """
  Abandons a wedged release: marks it terminal and touches **nothing else**.

  Returns `{:ok, release}`, or `{:noop, release}` if it had already reached a
  terminal state (so a double-click, or two operators, cannot fight).

  ## Why this and not "cancel by driving compensation"

  `Adoption.apply_service/3` refuses to plan while a release is active, and a
  release interrupted mid-compensation stays active forever — so before this
  existed, a wedged release meant that service could never be re-imported and
  there was no way out short of SQL. Two ways to offer an exit:

    * **Drive it through compensation.** More correct in principle: the saga
      undoes its own half-finished work. And more dangerous than anything else in
      this codebase, because compensation acts on a release whose recorded state
      you have already decided not to trust. `AdoptContainer.compensate/2` removes
      the managed container and restarts the original; `MigrateCopy.compensate/2`
      `File.rm_rf`s each recorded `dest`. Run that against a stale handle — hours
      old, on an install the operator has since repaired by hand — and it tears
      down the container that is currently serving, using a plan written before
      any of that happened. The whole reason the release is being abandoned is
      that nobody believes its state any more.

    * **Mark it terminal and leave every resource exactly as it is.** Honest, and
      it leaves orphans: a half-created container, a permanent home holding a
      copy, secrets imported by `AdoptCredentials`. Nothing is destroyed and
      nothing is claimed to have been undone.

  Only the second is offered. The first is not available anywhere in the UI, and
  should not be added without a way to re-verify the handles first — an operator
  who genuinely wants the rollback still has it, by retrying the import (which
  plans a fresh release against the world as it is now) or by removing the
  workload from the deployment page, both of which act on OBSERVED state.

  `:failed` rather than a new `:abandoned` status: the release did not complete,
  which is exactly what `:failed` means everywhere else in the system, and the
  `error_message` carries the rest. A dedicated status would ripple through every
  list of statuses for a state that behaves identically in all of them.

  ## The lease

  A lease that has run out belongs to a runner that is gone, and is cleared; "run out"
  is judged at `opts[:now]` when given, and otherwise now. A live one is left alone:
  its runner is inside a step that cannot be interrupted, and clearing the lease under it
  is what would let the deployment's next release (`deployment_leased_elsewhere?/2`) or a
  resumed runner start on top of that step.
  That runner finishes the step it is in, starts no other, and hands the lease back
  (`ReleaseRunner`'s stand-down). Either way the reconciler does not resume the
  release, since `:failed` is terminal.
  """
  @abandon_note "Abandoned by an operator. Nothing was stopped, removed or deleted: " <>
                  "no container, no volume, no directory, no secret. Any half-finished work " <>
                  "from this release is still on the host, exactly as it was."

  def abandon_release(%Release{} = release, opts \\ []) do
    note =
      case Keyword.get(opts, :by) do
        who when is_binary(who) and who != "" -> @abandon_note <> " (abandoned by #{who})"
        _ -> @abandon_note
      end

    case transition_release(release, :failed, Release.active_statuses(), error: note) do
      {:ok, abandoned} -> {:ok, clear_expired_lease(abandoned, opts[:now] || utc_now())}
      {:noop, _} = noop -> noop
    end
  end

  defp clear_expired_lease(%Release{id: id} = release, now) do
    {count, _} =
      Release
      |> where([r], r.id == ^id)
      |> where(^lease_run_out(now))
      |> Repo.update_all(set: [lease_owner: nil, lease_expires_at: nil, updated_at: naive_now()])

    if count == 1, do: get_release!(id), else: release
  end

  @doc "The exact wording an abandoned release records — the UI's confirmation quotes it."
  def abandon_note, do: @abandon_note

  @doc """
  Marks a release `:superseded` because a newer one is about to take over the same
  deployment. Returns `{:ok, release}`, or `{:noop, release}` if it was not in a state
  that may be handed over (already terminal, or `:rolling_back`).

  ## Terminal, and NOT compensated

  Same reasoning as `abandon_release/2`, reached from the other direction. Compensation
  would undeploy the container, sever ingress and withdraw the A records — for a
  deployment that is not going away, seconds before its replacement re-creates all
  three. The visible result of "I saved again" would be an outage.

  The successor re-plans the same steps against the configuration as it now stands, and
  every handler is required to be idempotent, so the half-finished work is not orphaned
  the way an abandoned release's is: it is converged over.

  ## Why the lease is left alone

  Deliberately not cleared, and this is the whole safety property. A superseded release
  may still have a runner inside a step that cannot be interrupted — an image pull, a
  health wait, a volume copy — and that runner keeps its lease heartbeating until the
  step returns. `ReleaseRunner.run/2` refuses to start a successor while any other
  release for the deployment holds a live lease, so leaving it set is what serializes
  the handover; clearing it here would let both runners call `orchestrator.deploy/1`
  for one container name.

  The outgoing runner drops the lease itself as soon as it notices, at its next step
  boundary. If it never does — a crashed node — the lease expires on its TTL and the
  successor proceeds. Either way the wait is bounded and nothing runs twice at once.
  """
  @supersede_note "Superseded by a newer release for this deployment. Nothing was stopped, " <>
                    "removed or deleted: the release that replaced it re-plans the same steps " <>
                    "against the configuration as it now stands."

  @supersedable_statuses [:planning, :provisioning]

  def supersede_release(%Release{} = release) do
    transition_release(release, :superseded, @supersedable_statuses, error: @supersede_note)
  end

  @doc "Whether `supersede_release/1` would move `release` from the status it has."
  def supersedable?(%Release{status: status}), do: status in @supersedable_statuses

  @doc "The wording a superseded release records."
  def supersede_note, do: @supersede_note

  @doc """
  Is some OTHER release for this release's deployment still holding a live lease?

  The handover gate. `releases_one_active_per_deployment` cannot answer this: the
  release being handed over is `:superseded`, which is terminal, so it has already left
  every active-status query — including `leased_deployment_ids/0` — while its runner may
  still be inside a step. Status says the handover happened; the lease says whether it
  has actually finished.
  """
  def deployment_leased_elsewhere?(%Release{id: id, deployment_id: deployment_id}, now \\ nil) do
    now = now || utc_now()

    Release
    |> where([r], r.deployment_id == ^deployment_id and r.id != ^id)
    |> where([r], not is_nil(r.lease_owner))
    |> where(^lease_live(now))
    |> Repo.exists?()
  end

  @doc """
  Drops the lease `owner` holds on a release without touching its status. Returns `:ok`,
  or `:noop` when the lease has already moved on (expired, or taken by someone else).

  Scoped to the owner for the same reason `renew_lease/3` is: a runner standing down
  must not clear a lease that has since been granted to another.
  """
  def clear_lease(release_id, owner) do
    {count, _} =
      Release
      |> where([r], r.id == ^release_id and r.lease_owner == ^owner)
      |> Repo.update_all(set: [lease_owner: nil, lease_expires_at: nil, updated_at: naive_now()])

    if count == 1, do: :ok, else: :noop
  end

  @doc """
  Compare-and-set a step status. `opts` may carry `:reason` (`{type, message}`) and
  `:handle` (stored in `resource_handle`). Returns `{:ok, step}` or `{:noop, step}`.

  With `lease: owner`, the transition is written only while `owner` holds the release's
  lease, and returns `{:lease_lost, holder}` otherwise (`holder` is whoever holds it now,
  or nil). The release row is locked `FOR SHARE` in the same transaction as the step
  update, so `acquire_lease/3` cannot hand the lease to another runner between the check
  and the write. "Holds" means what it means to `renew_lease/3`: the lease names `owner`.
  A lease that has run out still names its owner until another runner takes it, and no
  other runner can be running the step before then.
  """
  def transition_step(step, to, from_states, opts \\ [])

  def transition_step(%ReleaseStep{release_id: release_id} = step, to, from_states, opts)
      when is_atom(to) and is_list(from_states) do
    write = fn -> update_step(step, to, from_states, opts) end

    case Keyword.fetch(opts, :lease) do
      {:ok, owner} ->
        release_id |> under_lease(owner, write) |> transitioned(&step_transitioned/1)

      :error ->
        step_transitioned(write.())
    end
  end

  # Runs `write` only while `owner` holds the release's lease: `{:ok, result}`, or
  # `{:lease_lost, holder}` with whoever holds it now (or nil). The release row is locked
  # `FOR SHARE` in the same transaction as the write, so `acquire_lease/3` cannot hand the
  # lease to another runner between the check and the write. "Holds" means what it means
  # to `renew_lease/3`: the lease names `owner`. A lease that has run out still names its
  # owner until another runner takes it, and no other runner can be running before then.
  defp under_lease(_release_id, nil, _write),
    do: raise(ArgumentError, "a write under the lease needs the lease's owner, got nil")

  defp under_lease(release_id, owner, write) do
    Repo.transaction(fn ->
      held =
        Release
        |> where([r], r.id == ^release_id and r.lease_owner == ^owner)
        |> lock("FOR SHARE")
        |> select([r], r.id)
        |> Repo.one()

      if held, do: write.(), else: Repo.rollback({:lease_lost, lease_owner_of(release_id)})
    end)
    |> case do
      {:ok, _written} = ok -> ok
      {:error, {:lease_lost, _holder} = lost} -> lost
    end
  end

  defp transitioned({:ok, written}, transitioned), do: transitioned.(written)
  defp transitioned({:lease_lost, _holder} = lost, _transitioned), do: lost

  # For a write a handler makes in the middle of its step, which has no result to report
  # a lost lease through: the handler is stopped where it is, and the runner stands down.
  defp under_lease!(release_id, owner, write) do
    case under_lease(release_id, owner, write) do
      {:ok, written} -> written
      {:lease_lost, holder} -> raise LeaseLostError, release_id: release_id, holder: holder
    end
  end

  defp lease_owner_of(release_id) do
    Release
    |> where([r], r.id == ^release_id)
    |> select([r], r.lease_owner)
    |> Repo.one()
  end

  defp update_step(%ReleaseStep{id: id}, to, from_states, opts) do
    set =
      [status: to, updated_at: naive_now()]
      |> put_reason(Keyword.get(opts, :reason))
      |> put_fetch(:resource_handle, Keyword.fetch(opts, :handle))

    {count, _} =
      ReleaseStep
      |> where([s], s.id == ^id and s.status in ^from_states)
      |> Repo.update_all(set: set)

    {count, id}
  end

  defp step_transitioned({count, id}) do
    step = Repo.get!(ReleaseStep, id)

    if count == 1 do
      broadcast_release_updated(get_release!(step.release_id))
      {:ok, step}
    else
      {:noop, step}
    end
  end

  @doc """
  Merges `handle` into a step's `resource_handle` immediately, without touching its
  status. Returns the merged map.

  For provenance a handler must not lose if it dies mid-step.

  `ReleaseRunner` persists a handler's handle only at the completion compare-and-set,
  which is correct for describing what a step CREATED — but useless for a fact the
  handler learned by observing the world BEFORE it changed it. A node that dies between
  the side effect and that CAS has `reclaim_running_steps/2` return the step to
  `:pending` with its `resource_handle` untouched, so the re-run re-derives that fact
  from a world the first attempt already changed, and silently gets a different answer.
  `SyncDomain`'s created-vs-reclaimed is exactly that shape.

  Deliberately NOT a compare-and-set: it is called while the step is `:running` and
  owned by this runner, and it records something already true rather than advancing
  state. A no-op on a missing step id keeps handlers callable with a bare struct in unit
  tests.

  A handler passes `lease: ctx.lease_owner`, and the handle is then merged only while
  that runner holds the step's release's lease. Once another runner holds it, that runner
  has put the step back and is running it itself, and reads this handle to decide what
  its run and its compensation do; a write from the runner that lost it would land on
  that run. A refused write raises `LeaseLostError`, which stops the handler where it is.
  Without `:lease` the handle is merged unconditionally, for a step no runner is running:
  `RemovePreviousStack.remove_left_behind/1` recording what it removed for another
  release's failed step.
  """
  def record_step_handle(step, handle, opts \\ [])

  def record_step_handle(%ReleaseStep{id: nil}, handle, _opts) when is_map(handle), do: handle

  def record_step_handle(%ReleaseStep{id: id, release_id: release_id}, handle, opts)
      when is_map(handle) do
    write = fn -> merge_step_handle(id, handle) end

    case Keyword.fetch(opts, :lease) do
      {:ok, owner} -> under_lease!(release_id, owner, write)
      :error -> write.()
    end
  end

  defp merge_step_handle(id, handle) do
    merged = Map.merge(Repo.get!(ReleaseStep, id).resource_handle || %{}, handle)

    ReleaseStep
    |> where([s], s.id == ^id)
    |> Repo.update_all(set: [resource_handle: merged, updated_at: naive_now()])

    merged
  end

  @doc """
  Records a human-readable note on a step without touching its status.

  For the handler that SUCCEEDS while telling the operator something went wrong — of
  which `EnsureIngressProxy` is the whole category. It is best-effort by construction
  (`ensure_traefik/0` returns `{:error, :dns_token_missing}` on any LAN-only install,
  and failing there would make every routed deploy impossible), so it must complete;
  but a green step with no message is how a release reports `:running` for a route
  nothing is proxying.

  Typed `"note"`, so the release card can render it as what it is rather than as a
  failure on a step that succeeded.

  Safe against the runner's completion compare-and-set, which sets `status` and
  `resource_handle` and passes no `:reason` — `put_reason/2` skips a nil, so the note
  survives the step being completed.

  Also for a step that is waiting on something outside the app, to say what while it
  waits: `DeployContainer` hands it to the orchestrator as `:on_wait`. A nil note clears
  the step's note, and only a note: a step's failure reason stays.

  Broadcast on the release topics, so an open release card shows the note as it changes.

  Like `record_step_handle/3`: not a CAS (the step is `:running` and owned by this
  runner), written only under the lease a handler names with `lease: ctx.lease_owner`,
  raising `LeaseLostError` once another runner holds it, and a no-op on a bare struct so
  handlers stay callable in unit tests. A note written after the lease has moved would
  replace the new holder's note on its run of the step, or the reason it failed with.
  """
  def record_step_note(step, note, opts \\ [])

  def record_step_note(%ReleaseStep{id: nil}, _note, _opts), do: :ok

  def record_step_note(%ReleaseStep{release_id: release_id} = step, note, opts)
      when is_binary(note) or is_nil(note) do
    write = fn -> write_step_note(step, note) end

    case Keyword.fetch(opts, :lease) do
      {:ok, owner} -> under_lease!(release_id, owner, write)
      :error -> write.()
    end

    broadcast_step_changed(step)
  end

  defp write_step_note(%ReleaseStep{id: id}, note) when is_binary(note) do
    ReleaseStep
    |> where([s], s.id == ^id)
    |> Repo.update_all(set: [reason_type: "note", reason_message: note, updated_at: naive_now()])
  end

  defp write_step_note(%ReleaseStep{id: id}, nil) do
    ReleaseStep
    |> where([s], s.id == ^id and s.reason_type == "note")
    |> Repo.update_all(set: [reason_type: nil, reason_message: nil, updated_at: naive_now()])
  end

  defp broadcast_step_changed(%ReleaseStep{release_id: release_id}) do
    case get_release(release_id) do
      %Release{} = release -> broadcast_release_updated(release)
      nil -> :ok
    end
  end

  # --- Lease ----------------------------------------------------------------

  @doc """
  Atomically acquires/refreshes the lease for `owner` iff it is free (unset or
  expired). Returns `{:ok, release}` or `:taken`.
  """
  def acquire_lease(%Release{id: id}, owner, ttl_seconds \\ @default_lease_seconds) do
    now = utc_now()
    expires = DateTime.add(now, ttl_seconds, :second)

    {count, _} =
      Release
      |> where([r], r.id == ^id)
      |> where([r], is_nil(r.lease_owner) or r.lease_expires_at < ^now or r.lease_owner == ^owner)
      |> Repo.update_all(
        set: [lease_owner: owner, lease_expires_at: expires, updated_at: naive_now()]
      )

    if count == 1, do: {:ok, get_release!(id)}, else: :taken
  end

  @doc """
  Extends a lease `owner` ALREADY holds, without reading the release back.

  Distinct from `acquire_lease/3` on purpose. Acquiring answers "may I take this?"
  and grants an expired lease to whoever asks; renewing answers "do I still hold
  this?" and must NOT resurrect a lease that has already been handed to someone
  else — that would leave two runners both believing they own the release.

  Returns `:ok`, or `:lost` if the lease is gone (expired and taken, or stolen).
  Takes a bare id: the caller is a heartbeat that runs every few seconds for the
  whole length of a step, so preloading the release and its steps each time would
  be a lot of query for a single timestamp write.
  """
  def renew_lease(release_id, owner, ttl_seconds \\ @default_lease_seconds) do
    now = utc_now()
    expires = DateTime.add(now, ttl_seconds, :second)

    {count, _} =
      Release
      |> where([r], r.id == ^release_id and r.lease_owner == ^owner)
      |> Repo.update_all(set: [lease_expires_at: expires, updated_at: naive_now()])

    if count == 1, do: :ok, else: :lost
  end

  def lease_active?(%Release{lease_expires_at: nil}, _now), do: false

  def lease_active?(%Release{lease_expires_at: exp}, now),
    do: DateTime.compare(exp, DateTime.truncate(now, :second)) != :lt

  # When a lease has run out. Expiries are written truncated to the second, so a lease
  # renewed at 12:00:00.9 with a one-second TTL reads 12:00:01. `acquire_lease/3` grants
  # a lease to another runner only once `lease_expires_at < now`: that one is live through
  # 12:00:01 and has run out from 12:00:02. Every other reading of a lease uses the same
  # boundary. One that called it gone a second sooner (`<= now`) cleared, or stepped past,
  # a lease nobody else could take yet, while its runner was still renewing it.
  defp lease_live(now), do: dynamic([r], r.lease_expires_at >= ^now)

  defp lease_run_out(now),
    do: dynamic([r], is_nil(r.lease_expires_at) or r.lease_expires_at < ^now)

  # --- Secrets --------------------------------------------------------------

  @doc """
  Returns the plaintext secret for `{deployment_id, key}`, generating + persisting
  it (encrypted) on first call. Idempotent: a retry reuses the stored value.
  `generator` is a zero-arity fun returning the plaintext to create.
  """
  def get_or_create_secret(deployment_id, key, generator) when is_function(generator, 0) do
    case Repo.get_by(DeploymentSecret, deployment_id: deployment_id, key: key) do
      %DeploymentSecret{value: value} ->
        Crypto.decrypt(value)

      nil ->
        plaintext = generator.()

        %DeploymentSecret{}
        |> DeploymentSecret.changeset(%{
          deployment_id: deployment_id,
          key: key,
          value: Crypto.encrypt(plaintext)
        })
        |> Repo.insert(on_conflict: :nothing, conflict_target: [:deployment_id, :key])

        # Re-read to resolve the race where a concurrent writer won the insert.
        Repo.get_by!(DeploymentSecret, deployment_id: deployment_id, key: key).value
        |> Crypto.decrypt()
    end
  end

  @doc """
  Upserts an exact secret value for `{deployment_id, key}` (encrypted). Unlike
  `get_or_create_secret/3` this overwrites, so a shared credential can be
  propagated to a companion deployment with the *same* value the app uses.
  """
  def put_secret(deployment_id, key, plaintext) do
    %DeploymentSecret{}
    |> DeploymentSecret.changeset(%{
      deployment_id: deployment_id,
      key: key,
      value: Crypto.encrypt(plaintext)
    })
    |> Repo.insert(
      on_conflict: {:replace, [:value, :updated_at]},
      conflict_target: [:deployment_id, :key]
    )
  end

  @doc "Deletes the given secret keys for a deployment (for adoption-credentials rollback)."
  def delete_secrets(deployment_id, keys) when is_list(keys) do
    {count, _} =
      DeploymentSecret
      |> where([s], s.deployment_id == ^deployment_id and s.key in ^keys)
      |> Repo.delete_all()

    {:ok, count}
  end

  @doc """
  All decrypted secrets for a deployment as a `%{key => plaintext}` map.

  A secret that FAILS to decrypt is omitted and logged, never returned as `nil`.

  `Crypto.decrypt/1` returns `nil` when GCM verification fails — which in practice
  means the `homelab-iab-secrets` volume was recreated or `SECRET_KEY_BASE` changed,
  and the plaintext is gone for good. This map is merged straight into the container's
  env by the deploy path, so a `nil` here became an env var with no value handed to the
  daemon: an app would start against an empty password and either be rejected with a
  confusing auth error or, worse, treat its store as uninitialised.

  `Crypto`'s own moduledoc warns about exactly this shape for the `:error` atom ("would
  sail on to be JSON-encoded as the string \\"error\\" and used as a *password*"); the
  `nil` it returns instead was unfiltered at every call site. Dropping the key means the
  container is missing a variable it needs, which fails loudly and correctly, instead of
  being handed a blank one.
  """
  def decrypted_secrets(deployment_id) do
    DeploymentSecret
    |> where([s], s.deployment_id == ^deployment_id)
    |> Repo.all()
    |> decrypt_secrets()
  end

  @doc """
  Decrypts already-loaded `DeploymentSecret` rows. See `decrypted_secrets/1` for why a
  row that fails to decrypt is dropped rather than returned as `nil`.
  """
  def decrypt_secrets(secrets) when is_list(secrets) do
    secrets
    |> Enum.flat_map(fn secret ->
      case Crypto.decrypt(secret.value) do
        nil ->
          require Logger

          Logger.error(
            "[releases] secret #{secret.key} for deployment #{secret.deployment_id} could " <>
              "not be decrypted and is being omitted from the container env. The encryption " <>
              "key changed (the homelab-iab-secrets volume was recreated, or SECRET_KEY_BASE " <>
              "differs); this value is unrecoverable and must be re-entered."
          )

          []

        plaintext ->
          [{secret.key, plaintext}]
      end
    end)
    |> Map.new()
  end

  # --- helpers --------------------------------------------------------------

  defp preload_steps(nil), do: nil
  defp preload_steps(%Release{} = r), do: Repo.preload(r, :steps)

  defp ensure_steps(%Release{steps: %Ecto.Association.NotLoaded{}} = r),
    do: Repo.preload(r, :steps)

  defp ensure_steps(%Release{} = r), do: r

  defp put_kw(set, _key, nil), do: set
  defp put_kw(set, key, value), do: Keyword.put(set, key, value)

  defp put_reason(set, {type, message}) when is_binary(message),
    do: Keyword.merge(set, reason_type: to_string(type), reason_message: message)

  defp put_reason(set, _reason), do: set

  defp put_fetch(set, key, {:ok, value}), do: Keyword.put(set, key, value)
  defp put_fetch(set, _key, :error), do: set

  defp naive_now, do: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
  defp utc_now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
