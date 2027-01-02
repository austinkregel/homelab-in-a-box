defmodule Homelab.Deployments do
  @moduledoc """
  Context for managing deployments.

  A deployment represents an instance of an app template running
  within a tenant's space.
  """

  import Ecto.Query
  require Logger
  alias Homelab.Repo
  alias Homelab.Backups
  alias Homelab.Backups.Hold
  alias Homelab.Deployments.Datastore
  alias Homelab.Deployments.DeployFailure
  alias Homelab.Deployments.Deployment
  alias Homelab.Deployments.Environment
  alias Homelab.Deployments.Netns
  alias Homelab.Deployments.OperatorAction
  alias Homelab.Deployments.RouteHold
  alias Homelab.Deployments.RouteNetwork
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Deployments.ReleaseSteps.SetAsideStack
  alias Homelab.Deployments.{Access, Reclaim, Release, ReleaseRunner, Releases}
  alias Homelab.Infrastructure
  alias Homelab.Networking.Hostname
  alias Homelab.Observability.Stacks
  alias Homelab.Services.ActivityLog
  alias Homelab.SignInProvider
  alias Homelab.Stalwart

  @route_move_kind "route_move"

  @doc """
  Executes an adoption/import plan — adopts existing containers in place as
  managed deployments. See `Homelab.Deployments.Adoption.apply_plan/2`.
  """
  defdelegate apply_adoption_plan(plan, opts), to: Homelab.Deployments.Adoption, as: :apply_plan

  @doc """
  Every deployment, ordered the way an operator scans one: what needs attention
  first, then alphabetically.

  This had no `order_by` at all, so callers rendered rows in whatever order the
  database returned them. That is invisible on a full page and wrong on a
  truncated one — the Dashboard shows the first ten, which were an arbitrary ten
  rather than the ten worth looking at.

  Each carries its netns donor with the donor's template (`network_parent`), so a child
  stopped by its donor's stop can name the donor.
  """
  def list_deployments do
    Deployment
    |> preload([:tenant, :app_template, network_parent: :app_template])
    |> Repo.all()
    |> Enum.sort_by(&{attention_rank(&1.status), template_name(&1)})
  end

  defp attention_rank(:failed), do: 0
  defp attention_rank(:removing), do: 1
  defp attention_rank(:pending), do: 2
  defp attention_rank(:deploying), do: 3
  defp attention_rank(:stopped), do: 4
  defp attention_rank(:running), do: 5
  defp attention_rank(_), do: 6

  defp template_name(%Deployment{app_template: %{name: name}}) when is_binary(name),
    do: String.downcase(name)

  defp template_name(_), do: ""

  @doc "A space's deployments, each with its netns donor as `list_deployments/0` loads it."
  def list_deployments_for_tenant(tenant_id) do
    Deployment
    |> where(tenant_id: ^tenant_id)
    |> preload([:app_template, network_parent: :app_template])
    |> Repo.all()
  end

  @doc """
  Deployments that are waiting to be deployed and have no container to converge against:
  `:pending`, no `external_id`, and `:pending` since before `before`.

  The time bound is the caller's, and it is not optional — every planner creates rows
  and then plans, so a healthy deploy passes through exactly this shape for a moment.
  See `Reconciler.adopt_stranded_pending/1`, which pairs it with "no release has ever
  named this".
  """
  def list_stranded_pending(%DateTime{} = before) do
    Deployment
    |> where([d], d.status == :pending and is_nil(d.external_id))
    |> where([d], d.status_changed_at < ^DateTime.truncate(before, :second))
    |> preload([:tenant, :app_template])
    |> Repo.all()
  end

  def list_desired_states do
    Deployment
    |> where([d], d.status in [:pending, :deploying, :running, :failed])
    |> preload([:tenant, :app_template])
    |> Repo.all()
  end

  @doc """
  Deployments whose row names a container, whatever it says of it. One the operator
  stopped names none (`stop_deployment/1`), so it is never here.
  """
  @spec list_with_container() :: [Deployment.t()]
  def list_with_container do
    Deployment
    |> where([d], d.status != :removing and not is_nil(d.external_id))
    |> preload([:tenant, :app_template, :network_parent])
    |> Repo.all()
  end

  @doc "The deployments with one of `ids` that are there. Asks nothing for none."
  @spec list_by_ids([integer()]) :: [Deployment.t()]
  def list_by_ids([]), do: []

  def list_by_ids(ids) do
    Deployment
    |> where([d], d.id in ^ids)
    |> preload([:tenant, :app_template])
    |> Repo.all()
  end

  def get_deployment(id) do
    case Repo.get(Deployment, id) |> Repo.preload([:tenant, :app_template]) do
      nil -> {:error, :not_found}
      deployment -> {:ok, deployment}
    end
  end

  def get_deployment!(id) do
    Repo.get!(Deployment, id) |> Repo.preload([:tenant, :app_template])
  end

  @doc """
  The deployments a set of releases actually acts on, keyed by id — each release's anchor
  plus every deployment its steps name through `resource_handle["deployment_id"]`.

  This is what lets a release timeline say WHICH container came up healthy. A step's
  subject is otherwise invisible in the UI: the anchor is the only deployment a release
  row carries, and a stack release runs twenty-odd steps against rows it names only in
  step handles. Rendered without them, a 27-step Media deploy is a column of identical
  "Container healthy" lines.

  Preloads `network_parent`, so a `:netns_child_container` step can name the donor whose
  namespace the child joins — "which network they're in" is the question that step exists
  to answer, and the donor is the answer.

  One query for the whole page. Resolving per step would be twenty-seven.
  """
  def step_subjects(releases) do
    ids =
      releases
      |> List.wrap()
      |> Enum.flat_map(fn release ->
        steps = if is_list(release.steps), do: release.steps, else: []
        [release.deployment_id | Enum.flat_map(steps, &handle_deployment_id/1)]
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    by_ids(ids)
  end

  @doc """
  Deployments keyed by id, with the associations a label needs — the template that names
  them and the donor whose namespace they may sit in. Ids that no longer exist are simply
  absent, so a caller rendering history survives a deletion.
  """
  def by_ids(ids) do
    Deployment
    |> where([d], d.id in ^ids)
    |> preload([:app_template, network_parent: :app_template])
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  # Handles are written by planners (`&1.id`, an integer) and by handlers re-reading their
  # own target, so the value is normally an integer — but `active_release_driving/1`
  # compares the same field as text, and nothing constrains what a handler stores. Both
  # shapes are accepted rather than assumed.
  defp handle_deployment_id(%{resource_handle: %{"deployment_id" => id}}) when is_integer(id),
    do: [id]

  defp handle_deployment_id(%{resource_handle: %{"deployment_id" => id}}) when is_binary(id) do
    case Integer.parse(id) do
      {parsed, ""} -> [parsed]
      _ -> []
    end
  end

  defp handle_deployment_id(_step), do: []

  @doc """
  Re-reads which deployments live in this one's network namespace, with their templates.

  A fresh read rather than a cached association: the set changes when a SIBLING is
  edited, so a page holding a stale copy would show — and derive a donor's firewall env
  from — a group that no longer matches reality.
  """
  def reload_network_children(%Deployment{} = deployment) do
    Repo.preload(deployment, [network_children: [:app_template, :tenant]], force: true)
  end

  def get_deployment_for_tenant(tenant_id, id) do
    case Deployment
         |> where(tenant_id: ^tenant_id)
         |> where([d], d.id == ^id)
         |> preload([:tenant, :app_template])
         |> Repo.one() do
      nil -> {:error, :not_found}
      deployment -> {:ok, deployment}
    end
  end

  @doc """
  Creates a deployment. `attrs` can have variables for it, as
  `Homelab.Deployments.Environment.take_changes/1` takes them.
  """
  def create_deployment(attrs) do
    attrs
    |> insert_deployment()
    |> announce_deployment_change()
  end

  # Without the announcement, for `create_and_deploy_release/2`, which inserts inside a
  # transaction and announces once it commits.
  defp insert_deployment(attrs) do
    with {:ok, deployment} <- write_with_env(%Deployment{}, attrs, &Repo.insert/1),
         do: {:ok, Repo.preload(deployment, [:tenant, :app_template])}
  end

  # The row and its variables are both written, or neither is.
  defp write_with_env(deployment, attrs, write) do
    case Environment.take_changes(attrs) do
      {:ok, [], attrs} ->
        deployment |> changeset(attrs) |> write.()

      {:ok, changes, attrs} ->
        changeset = changeset(deployment, attrs)
        Repo.transact(fn -> write_both(changeset, changes, write) end)

      {:error, {field, message}} ->
        deployment
        |> changeset(Map.drop(attrs, [field, to_string(field)]))
        |> Ecto.Changeset.add_error(field, message)
        |> write.()
    end
  end

  defp changeset(deployment, attrs),
    do: deployment |> Deployment.changeset(attrs) |> refuse_sso_without_provider()

  # Only for a write that makes it so: an app that was on SSO before its provider went can
  # still be changed, and taken off it.
  defp refuse_sso_without_provider(changeset) do
    case sso_refusal(changeset) do
      nil ->
        changeset

      why ->
        if changeset.data.id && sso_refusal(Ecto.Changeset.change(changeset.data)) == why,
          do: changeset,
          else: Ecto.Changeset.add_error(changeset, :exposure_mode_override, why)
    end
  end

  defp sso_refusal(changeset) do
    if Netns.effective_exposure_for_changeset(changeset) == "sso_protected" do
      domain = Ecto.Changeset.get_field(changeset, :domain)
      others = Ecto.Changeset.get_field(changeset, :additional_domains) || []
      SignInProvider.sso_refusal([domain | Enum.map(others, & &1["host"])], changeset.data)
    end
  end

  defp write_both(changeset, changes, write) do
    with {:ok, written} <- write.(changeset),
         :ok <- Environment.apply(written, changes) do
      {:ok, Ecto.reset_fields(written, [:env_vars])}
    else
      {:error, {:invalid_env, message}} ->
        changeset |> Ecto.Changeset.add_error(:env, message) |> write.()

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  # The Backups page has a row per deployment. A write here, unlike a backup job's, is
  # announced nowhere else, so the page would not know one was created or deleted.
  defp announce_deployment_change({:ok, %Deployment{id: id}} = result) do
    :ok = Backups.announce_deployment_change(id)
    result
  end

  defp announce_deployment_change(error), do: error

  @doc """
  Updates a deployment. `attrs` can have changes to its variables, as
  `Homelab.Deployments.Environment.take_changes/1` takes them; the ones that are not
  mentioned stay.
  """
  def update_deployment(%Deployment{} = deployment, attrs) do
    with :ok <- Stalwart.check_update(deployment, attrs),
         {:ok, updated} <- write_with_env(deployment, attrs, &Repo.update/1) do
      updated = Repo.preload(updated, [:tenant, :app_template], force: true)

      # The Domain row is DERIVED from the deployment, and it used to be written once
      # at first deploy and never revisited — only `do_deploy/1` touched it, and that
      # runs on the create path only. So changing a deployment's domain left the old
      # row (with its TLS state and DNS-zone link) claiming this deployment, and never
      # created one for the new name at all.
      if domain_or_exposure_changed?(deployment, updated), do: sync_domain_records(updated)

      {:ok, updated}
    end
  end

  defp domain_or_exposure_changed?(before, mutated) do
    before.domain != mutated.domain or
      before.exposure_mode_override != mutated.exposure_mode_override
  end

  @doc """
  How many deployments are in each status, with every status present: one that no
  deployment is in counts 0.
  """
  def count_by_status do
    counts =
      Deployment
      |> group_by([d], d.status)
      |> select([d], {d.status, count(d.id)})
      |> Repo.all()
      |> Map.new()

    Map.new(Ecto.Enum.values(Deployment, :status), &{&1, Map.get(counts, &1, 0)})
  end

  def update_status(%Deployment{} = deployment, status, opts \\ []) do
    deployment
    |> Deployment.status_changeset(status, opts)
    |> Repo.update()
  end

  @doc """
  Atomically transitions a deployment's status, but only if the row is currently
  in one of `from_states`. This is a compare-and-set evaluated in the database, so
  it is race-free against the event stream and the reconciler both writing at once.

  Returns `{:ok, deployment}` if the transition was applied, or `{:noop, deployment}`
  if the guard did not match (some other writer already advanced the row).

  `opts` may carry `:error` (sets `error_message`; an explicit nil clears it) and
  `:external_id`. With `container: id` the guard also needs the row to name that container,
  so what was read about one container is never written onto the one that replaced it.
  """
  def transition_status(%Deployment{id: id}, to, from_states, opts \\ [])
      when is_atom(to) and is_list(from_states) do
    external_id = Keyword.get(opts, :external_id)

    set =
      [status: to, updated_at: naive_now()]
      |> set_given(:error_message, Keyword.fetch(opts, :error))
      |> maybe_set(:external_id, external_id)

    # See `Deployment`'s `:stop_reason`: it holds only while stopped with no container.
    set =
      if to == :stopped and is_nil(external_id),
        do: set,
        else: Keyword.put(set, :stop_reason, nil)

    # `status_changed_at` and `status_changed_from` move only when the status does:
    # `from_states` may name `to` (a `:running` row taking another healthy event), and
    # that is not a new entry. Postgres evaluates every SET expression against the row as
    # it was, so each CASE reads the old status.
    changed_at = Deployment.status_clock()

    {count, _} =
      Deployment
      |> where([d], d.id == ^id and d.status in ^from_states)
      |> naming_container(Keyword.fetch(opts, :container))
      |> update([d],
        set: [
          status_changed_at:
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE ? END",
              d.status,
              type(^to, d.status),
              d.status_changed_at,
              type(^changed_at, d.status_changed_at)
            ),
          status_changed_from:
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE ? END",
              d.status,
              type(^to, d.status),
              d.status_changed_from,
              d.status
            )
        ]
      )
      |> Repo.update_all(set: set)

    deployment = get_deployment!(id)
    if count == 1, do: {:ok, deployment}, else: {:noop, deployment}
  end

  defp naming_container(query, :error), do: query
  defp naming_container(query, {:ok, nil}), do: where(query, [d], is_nil(d.external_id))
  defp naming_container(query, {:ok, id}), do: where(query, [d], d.external_id == ^id)

  @doc """
  Records `external_id` only if the row does not already have one. Used after a
  guarded status transition no-ops (e.g. the `start`/health event raced ahead of
  the deploy call), so the container id is never lost.
  """
  def ensure_external_id(%Deployment{id: id}, external_id) when is_binary(external_id) do
    Deployment
    |> where([d], d.id == ^id and is_nil(d.external_id))
    |> Repo.update_all(set: [external_id: external_id, stop_reason: nil, updated_at: naive_now()])
  end

  def ensure_external_id(_deployment, _external_id), do: {0, nil}

  @doc """
  Records the id `deploy/1` just returned, overwriting any existing one.

  Distinct from `ensure_external_id/2`, which refuses to clobber. Converging a
  RUNNING deployment no-ops the status transition, and on DockerEngine a converge
  stops, removes and recreates the container — so it hands back a NEW id. Declining
  to write it there would leave `external_id` pointing at a container that no longer
  exists, and every later lookup (logs, stop, reconcile) would chase the corpse.

  The id from `deploy/1` is authoritative: it is the workload we just created.
  """
  def record_external_id(%Deployment{id: id}, external_id) when is_binary(external_id) do
    Deployment
    |> where([d], d.id == ^id)
    |> Repo.update_all(set: [external_id: external_id, stop_reason: nil, updated_at: naive_now()])
  end

  def record_external_id(_deployment, _external_id), do: {0, nil}

  @doc """
  Records which donor CONTAINER a netns child was just created against, from the spec
  it was deployed with. The child's create payload embeds that id, so once the donor is
  re-created the child cannot be started again; recording it is what lets
  `Netns.stale?/2` notice, since nothing else about the child's row changes when the
  donor moves. Any other spec clears it: the container has a network of its own.
  """
  def record_netns_parent(deployment, %{netns_child: true, network: "container:" <> parent_id}),
    do: put_netns_parent(deployment, parent_id)

  def record_netns_parent(%Deployment{netns_parent_external_id: nil}, _spec), do: :ok
  def record_netns_parent(deployment, _spec), do: put_netns_parent(deployment, nil)

  defp put_netns_parent(%Deployment{id: id}, parent_id) do
    {1, _} =
      Deployment
      |> where([d], d.id == ^id)
      |> Repo.update_all(set: [netns_parent_external_id: parent_id, updated_at: naive_now()])

    :ok
  end

  @doc """
  True when a deployment *should* carry a public Traefik route: it's in a reverse-
  proxy access mode AND has a domain. `:host`/`:service` deployments are never
  proxied (a host deployment with a stray domain is not routed). Requires
  `app_template` preloaded.
  """
  def ingress_published?(%Deployment{} = deployment) do
    is_binary(deployment.domain) and deployment.domain != "" and Access.proxy_mode?(deployment)
  end

  @doc """
  Makes a proxy-mode deployment publicly reachable by attaching its workload to its
  route network. No-op unless it's a proxy mode with a domain, or the workload has no
  container yet.

  Returns as `ensure_ingress_membership/2` does, and takes the same `labels`.
  """
  @spec publish_deployment(Deployment.t(), map() | nil) :: :ok | :unguarded | {:error, term()}
  def publish_deployment(deployment, labels \\ nil)
  def publish_deployment(%Deployment{external_id: nil}, _labels), do: :ok

  def publish_deployment(%Deployment{} = deployment, labels) do
    deployment = Repo.preload(deployment, [:tenant, :app_template])

    # Keyed on the deployment's OWN name — the route a release grants. A donor's route
    # membership belongs to its children and is granted by `ensure_ingress_membership/2`.
    if ingress_published?(deployment) do
      ensure_ingress_membership(deployment, labels)
    else
      :ok
    end
  end

  @doc """
  Attaches a workload to the network its route runs over when it must hold an endpoint
  there: a proxy-mode deployment with a domain, or a netns donor carrying a routed child's
  labels. A donor with no routed child stays single-homed. Idempotent — the driver reads
  "already exists in network" as success.

  The network is the one the running workload's Traefik label names, which is where Traefik
  looks for it. For its own route network, the network is made and Traefik put on it first
  (`RouteNetwork.prepare/2`), so both ends are there. The reconciler and the event listener
  call this for one app after another, so it does not wait for the host's routes to be read.

  Every attach outside a container's creation goes through here. A workload that would
  serve an app without the guard its access mode asks for is not attached, and the answer
  is `:unguarded` (`SpecBuilder.unguarded_apps/2`).

  `labels` are the running workload's, for a caller that already has them; without them
  the workload is asked.
  """
  @spec ensure_ingress_membership(Deployment.t(), map() | nil) ::
          :ok | :unguarded | {:error, term()}
  def ensure_ingress_membership(deployment, labels \\ nil)
  def ensure_ingress_membership(%Deployment{external_id: nil}, _labels), do: :ok

  def ensure_ingress_membership(%Deployment{} = deployment, labels) do
    deployment =
      Repo.preload(deployment, [:tenant, :app_template, network_children: :app_template])

    if (ingress_published?(deployment) or carries_child_routes?(deployment)) and
         container_attachable?(deployment) do
      with {:ok, labels} <- workload_labels(deployment, labels),
           do: attach_if_guarded(deployment, labels)
    else
      :ok
    end
  end

  defp attach_if_guarded(deployment, labels) do
    if SpecBuilder.unguarded_apps(deployment, labels) == [],
      do: attach(deployment, RouteNetwork.of_labels(labels) || RouteNetwork.name(deployment)),
      else: :unguarded
  end

  defp attach(deployment, network) do
    with :ok <- prepare_route_network(network),
         do: Homelab.Config.orchestrator().publish(deployment.external_id, network)
  end

  defp prepare_route_network(network) do
    if RouteNetwork.route_network?(network),
      do: RouteNetwork.prepare(network, :known),
      else: :ok
  end

  defp workload_labels(_deployment, labels) when is_map(labels), do: {:ok, labels}

  defp workload_labels(%Deployment{id: id, external_id: external_id}, nil) do
    case Homelab.Config.orchestrator().get_service(external_id) do
      {:ok, %{labels: labels}} -> {:ok, labels || %{}}
      {:error, :not_found} -> {:error, {:workload_not_found, id, external_id}}
      {:error, reason} -> {:error, {:workload_unreadable, id, reason}}
    end
  end

  @doc """
  The network Traefik reaches the deployment's running workload on, from its label: its
  own route network, or for a workload created before those existed, the system network or
  (a TCP route) its space's. `{:ok, nil}` when it has no workload, or one with no route.
  """
  @spec running_route_network(Deployment.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def running_route_network(%Deployment{external_id: nil}), do: {:ok, nil}

  def running_route_network(%Deployment{} = deployment) do
    case workload_labels(deployment, nil) do
      {:ok, labels} -> {:ok, RouteNetwork.of_labels(labels)}
      {:error, {:workload_not_found, _id, _external_id}} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Records that the deployment's running container lacks the guard its access mode asks
  for. `:recorded` the first time, and `:already` until `clear_unguarded_except/1`.
  """
  @spec record_unguarded(Deployment.t()) :: :recorded | :already
  def record_unguarded(%Deployment{id: id}) do
    {count, _} =
      Deployment
      |> where([d], d.id == ^id and is_nil(d.unguarded_at))
      |> Repo.update_all(set: [unguarded_at: DateTime.utc_now()])

    if count == 1, do: :recorded, else: :already
  end

  @doc "Clears `record_unguarded/1` for every deployment but `ids`, and returns those cleared."
  @spec clear_unguarded_except([integer()]) :: [Deployment.t()]
  def clear_unguarded_except(ids) do
    {_count, cleared} =
      Deployment
      |> where([d], not is_nil(d.unguarded_at) and d.id not in ^ids)
      |> select([d], d)
      |> Repo.update_all(set: [unguarded_at: nil])

    cleared
  end

  @doc "Why an app recorded by `record_unguarded/1` cannot be reached, and what to do."
  @spec unguarded_reason(Deployment.t()) :: String.t()
  def unguarded_reason(%Deployment{} = deployment) do
    case Access.effective_exposure(deployment) do
      :sso_protected ->
        "The running version has no SSO check, so it was taken off Traefik. " <>
          "Deploy the app again to add the check."

      :private ->
        "The running version has no LAN only check, so it was taken off Traefik. " <>
          "Deploy the app again to add the check."

      _not_proxied ->
        "The running version still has the route of its previous access mode, so it was " <>
          "taken off Traefik. Deploy the app again to remove the route."
    end
  end

  @doc """
  Records that an address of `deployment` is closed for `by`, whose container has a route for
  it without its check. `:recorded` when that was not known, also of another app. `:deleted`
  when `by` is gone, and with it the reason.
  """
  @spec record_closed_by(Deployment.t(), Deployment.t()) :: :recorded | :already | :deleted
  def record_closed_by(%Deployment{id: id}, %Deployment{id: by}) do
    {:ok, recorded} =
      Repo.transaction(fn ->
        # Held until the other row names it, so that it is not deleted in between.
        there? = Deployment |> where([d], d.id == ^by) |> lock("FOR KEY SHARE") |> Repo.exists?()
        if there?, do: set_closed_by(id, by), else: :deleted
      end)

    recorded
  end

  defp set_closed_by(id, by) do
    {count, _} =
      Deployment
      |> where([d], d.id == ^id and (is_nil(d.closed_by_id) or d.closed_by_id != ^by))
      |> Repo.update_all(set: [closed_by_id: by])

    if count == 1, do: :recorded, else: :already
  end

  @doc "Clears `record_closed_by/2` for every deployment but `ids`, and returns those cleared."
  @spec clear_closed_by_except([integer()]) :: [Deployment.t()]
  def clear_closed_by_except(ids) do
    {_count, cleared} =
      Deployment
      |> where([d], not is_nil(d.closed_by_id) and d.id not in ^ids)
      |> select([d], d)
      |> Repo.update_all(set: [closed_by_id: nil])

    cleared
  end

  @doc """
  Why an address recorded by `record_closed_by/2` cannot be reached, and what to do. `id` is
  the app it is closed for.
  """
  @spec closed_by_reason(integer()) :: String.t()
  def closed_by_reason(id) do
    case get_deployment(id) do
      {:ok, by} ->
        app = RouteHold.in_space(by)
        # Only an app that runs has a Stop.
        solve = if by.status == :running, do: "Deploy, stop or delete", else: "Deploy or delete"

        "The container of #{app} still has a route for the same address or a path of it, " <>
          "without the access that its settings ask for. Neither app can be reached there. " <>
          "#{solve} #{app}."

      {:error, :not_found} ->
        "The address was closed for an app that is deleted now. HIAB opens it at its next check."
    end
  end

  @doc """
  Whether this workload has a network endpoint that CAN be attached to another network.

  A container living in another container's namespace does not: the daemon refuses
  `/networks/<n>/connect` on it with a 403. It is still proxy-mode with a domain — a
  tunneled *arr app behind gluetun is exactly that — but its route is served by its
  DONOR, which SpecBuilder multi-homes onto its route network at create time via
  `bridge_networks`. There is nothing for an attach to do.
  """
  def attachable?(%Deployment{} = deployment) do
    not Netns.child?(deployment) and not Access.host_network_mode?(deployment)
  end

  # `attachable?/1` is about the container a deploy makes. One that is to leave another's
  # namespace lives there until a deploy has given it a container of its own.
  defp container_attachable?(deployment),
    do: attachable?(deployment) and not Netns.still_in_anothers?(deployment)

  @doc """
  Severs a deployment's public path by detaching its workload from the network its route
  runs over — Traefik loses the backend address and stops routing to it. Traefik itself
  stays on that network until `Infrastructure.sync_traefik_route_networks/0` finds that no
  route needs it.

  Detaching something already detached is a no-op, so this also cleans up a stale route
  after an access-mode change. A workload whose labels carry TCP routes only is left
  attached (`RouteNetwork.tcp_only?/1`), and no workload is ever taken off its space's
  network, which is how it reaches its own datastores.

  NOT safe at a netns donor carrying a routed child's labels: that endpoint is its
  children's only address and is restored only by re-creating the container. Callers on
  a transient path must check `carries_child_routes?/1` first.

  `labels` as for `ensure_ingress_membership/2`.
  """
  def unpublish_deployment(deployment, labels \\ nil)
  def unpublish_deployment(%Deployment{external_id: nil}, _labels), do: :ok

  def unpublish_deployment(%Deployment{} = deployment, labels) do
    deployment = Repo.preload(deployment, [:tenant, :app_template])

    # Same asymmetry as publishing: a workload with no endpoint of its own was never on a
    # route network, so there is nothing to detach and the daemon would refuse.
    if container_attachable?(deployment) do
      case workload_labels(deployment, labels) do
        {:ok, labels} ->
          sever_route(
            deployment.external_id,
            labels,
            RouteNetwork.of_labels(labels) || RouteNetwork.name(deployment)
          )

        {:error, {:workload_not_found, _id, _external_id}} ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    else
      :ok
    end
  end

  @doc """
  Detaches the workload `external_id` from `network` when that severs an HTTP route and
  nothing else: `network` is a route network or the system network, and `labels` carry more
  than TCP routes. Otherwise `:ok` with nothing done.
  """
  @spec sever_route(String.t(), map(), String.t()) :: :ok | {:error, term()}
  def sever_route(external_id, labels, network) do
    severable? =
      RouteNetwork.route_network?(network) or network == Infrastructure.internal_network()

    if severable? and not RouteNetwork.tcp_only?(labels),
      do: Homelab.Config.orchestrator().unpublish(external_id, network),
      else: :ok
  end

  @doc """
  Every deployment whose ingress membership the reconciler's invariant owns (any
  status), preloaded: those holding a domain, plus netns donors of a domain-holding
  child. A gluetun donor holds no domain, so a `domain`-only filter cannot see it.

  `Access.proxy_mode?/1` has no SQL form, so the subquery narrows the rows and
  `carries_child_routes?/1` decides them against the preloaded children.
  """
  def list_ingress_deployments do
    donors_of_named_children =
      from(c in Deployment,
        where: not is_nil(c.network_parent_id) and not is_nil(c.domain) and c.domain != "",
        select: c.network_parent_id
      )

    Deployment
    |> where(
      [d],
      (not is_nil(d.domain) and d.domain != "") or d.id in subquery(donors_of_named_children)
    )
    |> preload([:tenant, :app_template, network_children: :app_template])
    |> Repo.all()
  end

  @doc "Every deployment whose route asks the sign-in provider, by name."
  @spec list_on_sso() :: [Deployment.t()]
  def list_on_sso do
    Enum.filter(
      list_deployments(),
      &(own_domain?(&1) and &1.status != :removing and
          Access.effective_exposure(&1) == :sso_protected)
    )
  end

  @doc """
  The deployment routed at `hostname`, or nil.

  Answers the reverse of the routing labels: given a Host header that reached the plane
  because nothing else would take it, which deployment was SUPPOSED to answer? Both
  places a hostname can be stored are searched, because both become Traefik routers —
  `domain`, and every `additional_domains` entry (see
  `SpecBuilder.additional_domain_labels/2`).

  Only deployments that hold a primary `domain` are considered, which is not a
  shortcut: `SpecBuilder.build_routing_labels/2` emits no router at all without one, so
  a row with aliases and no domain was never routed and cannot be what a request was
  looking for.

  The exact-`domain` match is tried alone first. It is what nearly every held request
  is, and it keeps the common case — including a flood of requests to a name that is
  down — off the alias scan.
  """
  @spec get_deployment_by_hostname(String.t() | nil) :: Deployment.t() | nil
  def get_deployment_by_hostname(hostname) do
    case Hostname.normalize(hostname) do
      nil -> nil
      host -> Repo.one(from d in routed_by_domain(host), limit: 1) || by_alias(host)
    end
  end

  defp routed_by_domain(host) do
    from d in Deployment, where: d.domain == ^host, preload: [:tenant, :app_template]
  end

  # `additional_domains` is a JSON column of objects, so there is no index to match a
  # host against. The `LIKE` narrows the rows Postgres hands back to the ones whose JSON
  # so much as mentions the name — a prefilter, not the check: it also matches
  # `not-#{host}` and a host appearing in some other key, so the entry's `"host"` is
  # still compared exactly in Elixir.
  #
  # Gated on `valid?/1`, which is where the LIKE pattern gets its safety: `normalize/1`
  # lowercases and strips a paste apart but does NOT constrain the alphabet, so a Host
  # header carrying `%` or `_` would otherwise reach the pattern as a wildcard. Nothing
  # is lost by refusing it — every stored alias is a validated hostname, so a host that
  # is not one cannot match a row.
  defp by_alias(host) do
    if Hostname.valid?(host), do: scan_aliases(host)
  end

  defp scan_aliases(host) do
    Deployment
    |> where([d], not is_nil(d.domain) and d.domain != "")
    |> where([d], fragment("?::text LIKE ?", d.additional_domains, ^"%#{host}%"))
    |> preload([:tenant, :app_template])
    |> Repo.all()
    |> Enum.find(&aliased?(&1, host))
  end

  defp aliased?(%Deployment{additional_domains: domains}, host) do
    domains
    |> List.wrap()
    |> Enum.any?(fn entry -> is_map(entry) and entry["host"] == host end)
  end

  @doc "Lists ingress-published deployments currently in `:running`, preloaded."
  def list_published_running do
    Deployment
    |> where([d], d.status == :running and not is_nil(d.domain) and d.domain != "")
    |> preload([:tenant, :app_template])
    |> Repo.all()
  end

  @doc "Deployments carrying at least one TCP route, preloaded."
  def list_tcp_routed do
    Deployment
    |> where([d], fragment("cardinality(?) > 0", d.tcp_routes))
    |> preload([:tenant, :app_template])
    |> Repo.all()
  end

  @doc """
  Every deployment whose own container Traefik reaches (`SpecBuilder.carries_route?/1`), in
  any status, preloaded: the ones that have a route network.

  The query narrows the rows to those with a domain or a TCP route, and the netns donors of
  such a child; whether each really is routed has no SQL form.
  """
  @spec list_route_carriers() :: [Deployment.t()]
  def list_route_carriers do
    named =
      dynamic(
        [d],
        (not is_nil(d.domain) and d.domain != "") or
          fragment("cardinality(?) > 0", d.tcp_routes)
      )

    donors =
      Deployment
      |> where(^named)
      |> where([d], not is_nil(d.network_parent_id))
      |> select([d], d.network_parent_id)

    Deployment
    |> where(^dynamic([d], ^named or d.id in subquery(donors)))
    |> order_by([d], asc: d.id)
    |> preload([:tenant, :app_template, network_children: :app_template])
    |> Repo.all()
    |> Enum.filter(&SpecBuilder.carries_route?/1)
  end

  @doc """
  The deployments with one of `ids`, or whose workload is one of `external_ids`, preloaded
  as `list_route_carriers/0` does.
  """
  @spec list_deployments_among([integer()], [String.t()]) :: [Deployment.t()]
  def list_deployments_among(ids, external_ids) do
    Deployment
    |> where([d], d.id in ^ids or d.external_id in ^external_ids)
    |> order_by([d], asc: d.id)
    |> preload([:tenant, :app_template, network_children: :app_template])
    |> Repo.all()
  end

  @doc "All non-nil external_ids across every deployment, for orphan detection."
  def list_all_external_ids do
    Deployment
    |> where([d], not is_nil(d.external_id))
    |> select([d], d.external_id)
    |> Repo.all()
  end

  @doc "All deployment ids, for the reconciler's adoption-protection check."
  def list_all_ids do
    Deployment
    |> select([d], d.id)
    |> Repo.all()
  end

  defp maybe_set(set, _key, nil), do: set
  defp maybe_set(set, key, value), do: Keyword.put(set, key, value)

  defp set_given(set, _key, :error), do: set
  defp set_given(set, key, {:ok, value}), do: Keyword.put(set, key, value)

  defp naive_now, do: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

  def mark_for_removal(%Deployment{} = deployment) do
    update_status(deployment, :removing)
  end

  def mark_reconciled(%Deployment{} = deployment) do
    deployment
    |> Deployment.reconciled_changeset()
    |> Repo.update()
  end

  @doc """
  Deletes a deployment row.

  Refused while anything is living in its network namespace. A child cannot survive
  losing its donor — its `NetworkMode` names a container id that would no longer exist,
  so the daemon refuses to start it — and the alternative to refusing is worse than a
  broken child: silently reattaching a tunneled app to the tenant network puts its
  traffic OUTSIDE the VPN, which for the apps people put behind gluetun is the one
  outcome the whole arrangement exists to prevent. The database enforces this too
  (`on_delete: :restrict`); this is the version that can explain itself.

  Its DNS records go first, and a provider that refuses to delete one refuses the deletion:
  `{:error, {:dns_deletion_failed, [{name, reason}]}}`, with the row kept. See
  `Networking.cleanup_deployment_dns_records/1`.
  """
  def delete_deployment(%Deployment{} = deployment) do
    case Netns.children(Repo.preload(deployment, :network_children)) do
      [] ->
        with :ok <- Homelab.Networking.cleanup_deployment_dns_records(deployment.id),
             do: deployment |> Repo.delete() |> announce_deployment_change()

      children ->
        {:error, {:netns_donor_in_use, Enum.map(children, & &1.id)}}
    end
  end

  @doc """
  Removes the deployment's container and records that the operator stopped it. A stack
  release leaves a netns child stopped this way out (`netns_stack_steps/1`); starting it
  clears the mark.

  A netns donor's children are stopped first, each recorded as stopped because its
  donor is (`:donor_stopped`): removing the donor would leave a running child with only
  its loopback interface (see `Netns`). Starting the donor brings those children back
  (`start_deployment/1`). A child whose container cannot be removed fails the stop with
  `{:netns_child_not_stopped, child_id, child_name, reason}` before the donor is touched;
  children stopped before it stay stopped.

  Refused with `{:error, {:moving_to_own_network, id}}` while a move has the deployment, or
  anything it shares a namespace with, in hand (`plan_route_move/1`): the move would bring
  the app back up, or the stop would remove the only container it has left. So are
  `restart_deployment/1` and `destroy_deployment/1`.
  """
  @spec stop_deployment(Deployment.t()) :: {:ok, Deployment.t()} | {:error, term()}
  def stop_deployment(%Deployment{} = deployment) do
    deployment = Repo.preload(deployment, [:tenant, :app_template])

    unless_moving(deployment, fn ->
      with :ok <- not_held(deployment),
           :ok <- none_held(Netns.children(deployment)),
           :ok <- stop_netns_children(deployment) do
        stop_for(deployment, :operator)
      end
    end)
  end

  defp unless_moving(%Deployment{} = deployment, action) do
    ids = [deployment.id | Enum.map(Netns.children(deployment), & &1.id)]
    OperatorAction.run(ids, fn -> refuse_while_moving(deployment) end, action)
  end

  # A move goes round with the whole namespace, so a member that is not in the release
  # itself, a child the operator stopped, is refused with the others.
  defp refuse_while_moving(%Deployment{} = deployment) do
    donor_id = deployment.network_parent_id || deployment.id

    case Enum.find([deployment.id, donor_id], &moving?/1) do
      nil -> :ok
      _member -> {:error, {:moving_to_own_network, deployment.id}}
    end
  end

  defp moving?(deployment_id) do
    release = Releases.active_release_driving(deployment_id)
    release != nil and kind(release) == @route_move_kind
  end

  # A backup or a restore has the container stopped and its files open, and starts it again
  # when it is done (`Homelab.Backups.Hold`).
  defp not_held(%Deployment{id: id}),
    do: if(Hold.held?(id), do: {:error, :held_for_backup}, else: :ok)

  defp none_held(deployments) do
    if Enum.any?(deployments, &Hold.held?(&1.id)), do: {:error, :held_for_backup}, else: :ok
  end

  # Every child with a container in the donor's namespace, oldest first, stopping at the
  # first that cannot be stopped. The preload is unordered, so the order is set here.
  defp stop_netns_children(%Deployment{} = donor) do
    donor
    |> reload_network_children()
    |> Netns.children()
    |> Enum.filter(&is_binary(&1.external_id))
    |> Enum.sort_by(& &1.id)
    |> Enum.reduce_while(:ok, fn child, :ok ->
      case stop_for(child, :donor_stopped) do
        {:ok, _child} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, {:netns_child_not_stopped, child.id, child.app_template.name, reason}}}
      end
    end)
  end

  # A container the orchestrator could not remove may still be running, so the row keeps
  # naming it and is not marked stopped.
  defp stop_for(%Deployment{} = deployment, reason) do
    with :ok <- undeploy_container(deployment) do
      deployment
      |> Deployment.stop_changeset(reason)
      |> Repo.update()
    end
  end

  @doc """
  Deploys a deployment's container from its row, replacing the one it has, through a
  release: this plans it, enqueues it and returns `{:ok, %Release{}}`.

  The release is what holds the deployment's lease while the container is replaced, so
  the reconciler (convergence, the ingress invariant, the sweeps) and every other
  release leave the deployment to it; it also gates on health and gives back the
  previous container when the deploy fails. Its steps are a config save's
  (`reconverge_release/1`), recorded as kind `"start"`.

  A netns donor with containers living in its namespace is not replaced on its own: that
  cuts every one of them off (see `Netns`). Its whole stack goes round in a release
  instead (`redeploy_netns_stack/2`). So does a donor whose children were stopped by its
  stop (`stop_deployment/1`), which brings them back with it; a child the operator
  stopped stays stopped.

  A spec that cannot be built is refused here, before anything is planned, with the
  build's reason. So is every release for a deployment that is being moved onto its route
  network (`plan_route_move/1`), with `{:moving_to_own_network, id}`.
  """
  @spec start_deployment(Deployment.t()) :: {:ok, Release.t()} | {:error, term()}
  def start_deployment(%Deployment{} = deployment) do
    deployment = with_associations(deployment)

    case start_route(deployment) do
      {:ok, :stack, _anchor_id} -> redeploy_netns_stack(deployment)
      {:ok, :replace, _anchor_id} -> plan_replace_release(deployment, "start")
      {:error, _reason} = refused -> refused
    end
  end

  @doc """
  Plans the release that moves a deployment stranded on a Swarm service
  (`deployment.external_id`) onto the active orchestrator, and enqueues it. Returns
  `{:ok, release}`, recorded as kind `"reclaim"`. See `Reclaim`.

  A Start's steps, with `ReleaseSteps.RemoveSwarmService` and then
  `ReleaseSteps.AwaitSwarmTasks` between the image pull and the container: the image is on
  the host before the service is removed, and the container is deployed only once the
  service's task containers are gone. It is the one release the stranded check
  (`refuse_stranded/2`) lets through for a stranded deployment, because it removes the
  service it is stranded on. The release's runner holds
  the deployment's lease through all of it, and `supersede_or_refuse/2` refuses to hand a
  Reclaim release over, so no other release is planned or run for the deployment while
  its Swarm task may still be alive.

  Refused with nothing planned, as a Start is: a spec that does not build, judged with
  `external_id` cleared as the container step will read it, or a release already driving
  the deployment that would not hand over. Also refused, with `{:netns_donor_in_use, ids}`,
  for a deployment that has containers living in its network namespace, or children
  stopped by its stop, naming those children: its Start takes
  the whole stack round (`redeploy_netns_stack/2`), which has no step for a Swarm service.
  """
  @spec reclaim_release(Deployment.t()) :: {:ok, Release.t()} | {:error, term()}
  def reclaim_release(%Deployment{external_id: service_id} = deployment)
      when is_binary(service_id) do
    deployment = with_associations(deployment)

    case start_route(%{deployment | external_id: nil}) do
      {:ok, :replace, _anchor_id} ->
        steps =
          prepare_steps() ++
            member_steps([deployment]) ++
            [
              %{
                stage: :prepare,
                type: :remove_swarm_service,
                resource_handle: %{"service_id" => service_id}
              },
              %{
                stage: :prepare,
                type: :await_swarm_tasks,
                resource_handle: %{"service_id" => service_id}
              }
            ] ++ workload_steps() ++ ingress_steps()

        plan_and_enqueue(deployment, steps, "reclaim")

      {:ok, :stack, _anchor_id} ->
        {:error,
         {:netns_donor_in_use,
          deployment
          |> Netns.children()
          |> Enum.filter(&starts_with_donor?/1)
          |> Enum.map(& &1.id)}}

      {:error, _reason} = refused ->
        refused
    end
  end

  # How a Start replaces this deployment, and the deployment its release is anchored on.
  # A donor with containers in its namespace, or with children stopped because it was,
  # takes its whole stack round, anchored on the stack's donor. Anything else is replaced
  # on its own, once its spec builds; a spec that does not build is the Start's refusal.
  defp start_route(%Deployment{} = deployment) do
    if Enum.any?(Netns.children(deployment), &starts_with_donor?/1) do
      {:ok, :stack, stack_anchor(deployment).id}
    else
      with {:ok, _spec} <- SpecBuilder.build(deployment), do: {:ok, :replace, deployment.id}
    end
  end

  # A child its donor's Start takes round with it: one whose row names a container in the
  # donor's namespace, or one stopped by the donor's stop.
  defp starts_with_donor?(%Deployment{} = child),
    do: is_binary(child.external_id) or Deployment.donor_stopped?(child)

  @doc """
  Restarts a deployment's workload. On Swarm this returns once Swarm has decided the
  update, so a failure carries Swarm's verdict (rolled back, paused, ...) as the reason.
  """
  @spec restart_deployment(Deployment.t()) ::
          {:ok, Deployment.t()} | {:error, :not_deployed | term()}
  def restart_deployment(%Deployment{external_id: nil}), do: {:error, :not_deployed}

  def restart_deployment(%Deployment{} = deployment) do
    unless_moving(deployment, fn ->
      with :ok <- not_held(deployment),
           :ok <- Homelab.Config.orchestrator().restart(deployment.external_id) do
        update_status(deployment, :deploying)
      end
    end)
  end

  @doc """
  Removes a deployment's DNS records, its container and then its DB row.

  The DNS records go first, while nothing has been stopped: a provider that refuses to
  delete one refuses the removal, `{:error, {:dns_deletion_failed, [{name, reason}]}}`, and
  the app keeps running at its names. Deleting the row without them would leave records
  live that nothing in HIAB points at any more.

  The row is deleted *only* if the container removal succeeds, so a failed undeploy can
  never strand a labeled container with no deployment record (which the orphan sweep would
  then reap). On failure the row is kept and marked `:failed` with the error, so the
  user sees it and can retry the delete once Docker is reachable.

  Refused outright while anything lives in this deployment's network namespace — see
  `delete_deployment/1` for why detaching the children silently is the worse option.
  """
  def destroy_deployment(%Deployment{} = deployment) do
    deployment = Repo.preload(deployment, [:tenant, :app_template, :network_children])

    case Netns.children(deployment) do
      [] ->
        unless_moving(deployment, fn -> destroy_unless_held(deployment) end)

      children ->
        {:error, {:netns_donor_in_use, Enum.map(children, & &1.id)}}
    end
  end

  defp destroy_unless_held(deployment) do
    with :ok <- not_held(deployment), do: destroy_with_records(deployment)
  end

  defp destroy_with_records(deployment) do
    Homelab.Networking.while_removing(deployment.id, fn ->
      with :ok <- Homelab.Networking.cleanup_deployment_dns_records(deployment.id),
           do: do_destroy(deployment)
    end)
  end

  defp do_destroy(deployment) do
    case undeploy_container(deployment) do
      :ok ->
        remove_route_network(deployment)
        deployment |> Repo.delete() |> announce_deployment_change()

      {:error, reason} ->
        _ = update_status(deployment, :failed, error: "Undeploy failed: #{inspect(reason)}")
        {:error, {:undeploy_failed, reason}}
    end
  end

  # A network that could not be removed does not keep the deployment: once the row is gone
  # no route wants the network, and `Infrastructure.sync_traefik_route_networks/0` removes
  # it. On Swarm that is the usual way, since a removed service's task holds its networks
  # until it has stopped.
  defp remove_route_network(%Deployment{} = deployment) do
    if SpecBuilder.carries_route?(deployment) do
      network = RouteNetwork.name(deployment)

      with {:error, reason} <- RouteNetwork.remove(network),
           do: Logger.info("[deployments] #{network} not removed yet: #{inspect(reason)}")
    end
  end

  defp undeploy_container(%Deployment{external_id: nil}), do: :ok

  defp undeploy_container(%Deployment{external_id: external_id}),
    do: Homelab.Config.orchestrator().undeploy(external_id)

  @doc """
  Re-creates a deployment's workload from its row: `start_deployment/1` under another
  name. Returns the planned release.

  The release CONVERGES rather than undeploying first, and the difference is downtime:
  the image is pulled before anything is replaced, so the old workload keeps serving
  through the download, and a deploy that fails gives it back.
  """
  @spec recreate_deployment(Deployment.t()) :: {:ok, Release.t()} | {:error, term()}
  def recreate_deployment(%Deployment{} = deployment) do
    start_deployment(deployment)
  end

  def change_deployment(%Deployment{} = deployment, attrs \\ %{}) do
    Deployment.changeset(deployment, attrs)
  end

  @doc """
  Creates a deployment record and immediately deploys the container.
  Returns `{:ok, deployment}` on success or `{:error, reason}` on failure.
  The Docker event listener will transition status to `:running` once the
  container starts.
  """
  def deploy_now(attrs) do
    with {:ok, deployment} <- create_deployment(attrs) do
      do_deploy(deployment)
    end
  end

  @doc """
  Creates a deployment and provisions it through the durable release saga —
  the replacement for `deploy_now/1`, which deploys imperatively inside the caller's
  request with no release row, no health gate, no ingress-after-healthy and no
  rollback.

  Returns `{:ok, %{deployment: deployment, release: release}}`. Callers need both: the
  deployment to redirect to, the release to show progress against.

  ## The pre-flight is the point

  `SpecBuilder.build/2` is run synchronously against the app and every companion
  BEFORE anything is created or planned. Without it the saga swallows the single most
  common deploy error: `deploy_now/1` returns `{:error, {:missing_required_env, [...]}}`
  in-request and the wizard flashes it, whereas an unchecked saga would create the row,
  enqueue the job, hand the operator a green "deployment started", and then roll the
  whole thing back seconds later in the background. A silently-reverted success is
  worse than a loud failure.

  Inside the transaction it is a pure read over rows already loaded, and `DeployContainer`
  rebuilds the spec anyway. The one outside answer a spec needs, whether ACME is ready
  (`Infrastructure.acme_ready?/0`, which looks the base domain up in public DNS), is asked
  once before the transaction opens and passed in as `acme_ready?:`, so no transaction or
  connection is held open across a DNS lookup.

  ## Why the enqueue is outside the transaction

  Create-and-plan is one `Repo.transaction`, so a failed plan cannot leave a deployment
  row with no release. The Oban insert cannot join it: Oban runs on `Homelab.ObanRepo`,
  a physically separate Postgres, so there is no transaction spanning both.

  That is a property, not a wart. Enqueuing inside would be a lie (the job would be
  visible to a worker before the release row committed); enqueuing after means the only
  failure window leaves a committed `:planning` release with no job — and
  `Reconciler.resume_stuck_releases/0` re-enqueues exactly those on its next tick. The
  system converges; it does not lose the deploy.
  """
  def create_and_deploy_release(attrs, companions \\ []) when is_list(companions) do
    acme_ready? = Homelab.Infrastructure.acme_ready?()

    Repo.transaction(fn ->
      with {:ok, deployment} <- insert_deployment(attrs),
           deployment = get_deployment!(deployment.id),
           # The same set `plan_deploy_release/3` will plan, built by the same function, so
           # the pre-flight cannot check a different set from the one that gets deployed.
           # It is passed twice over: once as the things to BUILD (with the app), and once
           # as the donors this release will bring up, which is what lets the netns
           # liveness check be skipped for exactly those.
           all_companions = companion_set(deployment, companions),
           :ok <- preflight_specs([deployment | all_companions], all_companions, acme_ready?),
           {:ok, release} <- plan_deploy_release(deployment, companions, []) do
        %{deployment: deployment, release: release}
      else
        {:error, reason} -> Repo.rollback(reason)
        other -> Repo.rollback(other)
      end
    end)
    |> case do
      {:ok, %{deployment: deployment, release: release} = result} ->
        announce_deployment_change({:ok, deployment})
        ReleaseRunner.enqueue_or_log(release)
        {:ok, result}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Fails on the FIRST unbuildable spec and returns that reason verbatim, so callers
  # keep matching on `{:error, {:missing_required_env, keys}}` exactly as they do
  # against `deploy_now/1`.
  #
  # With ONE exception, and it is narrow on purpose. `SpecBuilder.resolve_netns_donor/1`
  # fails closed on a donor that has no container yet — correctly, because a create
  # naming an absent container produces one the daemon will never start. But a donor
  # THIS release is about to deploy has exactly that shape at plan time, and the release
  # is what establishes the precondition: the donor is planned first and awaited healthy
  # before the child's container is created. SpecBuilder's own comment says as much.
  # Asserting it here made `create_and_deploy_release/2` unable to create a netns child
  # at all — the transaction rolled back and no deployment was written.
  #
  # Scoped to donors in this release's companion set, not to netns errors in general: a
  # donor that is genuinely missing, or one nothing is going to deploy, still fails fast.
  # And it costs no other coverage — `SpecBuilder.build/1` validates required env BEFORE
  # it resolves the donor, so everything the pre-flight exists for has already run by
  # the time this error can be returned.
  defp preflight_specs(deployments, companions, acme_ready?) do
    deployable = MapSet.new(companions, & &1.id)

    Enum.reduce_while(deployments, :ok, fn deployment, :ok ->
      case SpecBuilder.build(with_associations(deployment), acme_ready?: acme_ready?) do
        {:ok, _spec} ->
          {:cont, :ok}

        {:error, {:netns_donor_not_running, donor_id}} = error ->
          if MapSet.member?(deployable, donor_id), do: {:cont, :ok}, else: {:halt, error}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  @doc """
  The deployment with the associations every access-mode predicate reads.

  A no-op for rows the caller already loaded — which is all of them on the common path,
  where re-fetching by id would query the same deployment three times.
  """
  def with_associations(%Deployment{} = deployment),
    do: Repo.preload(deployment, [:tenant, :app_template])

  @doc """
  Provisions a deployment (and any companion deployments) durably via the release
  saga instead of the imperative in-request path: plans the ordered steps and
  enqueues `ReleaseRunner`. Every image, the companions' and the app's, is pulled
  first. Companions are deployed and awaited healthy before the app, the app is
  awaited, then the name and reachability steps run — each of which skips itself at
  runtime when the deployment holds no name to publish.

  Both `app` and each companion must already exist as `:pending` deployment rows
  (their environments carry any shared credentials). Returns `{:ok, release}`.

  This is the path that fixes multi-stage deploys: a release can only reach
  `:running` once its `:app_container` step has run, and a failure rolls back the
  companions so nothing is orphaned.

  `opts[:replacing]` are deployments this release puts others in place of. Each is deleted
  with its volumes once the new ones are up and have their address
  (`ReleaseSteps.RemoveReplacedApp`).

  `opts[:plan]` is stored on the release: `Homelab.Deployments.FailedInstall.plan/3` for an
  install that is to leave nothing behind when it fails.

  `opts[:set_up]` are steps that run once the app has its name and its route, and
  `opts[:await_health_ms]` is how long each container may take to become ready, when that is
  longer than usual.
  """
  def deploy_release(%Deployment{} = app, companions \\ [], opts \\ [])
      when is_list(companions) do
    with {:ok, release} <- plan_deploy_release(app, companions, opts) do
      ReleaseRunner.enqueue_or_log(release)
      {:ok, release}
    end
  end

  # The plan, without the enqueue. Split out so `create_and_deploy_release/2` can put
  # the whole create-and-plan inside one transaction and enqueue only after it commits
  # (Oban lives on a different repo — see that function).
  defp plan_deploy_release(%Deployment{} = app, companions, opts) do
    replaced = Keyword.get(opts, :replacing, [])

    case running_netns_donor(app) do
      nil -> plan_companion_release(app, companions, replaced, opts)
      donor when replaced == [] -> plan_stack_with_member(donor, companions)
      donor -> {:error, {:replacing_behind_running_netns_donor, donor.id}}
    end
  end

  # A child joining a donor that already has a container. Deploying the donor as this
  # child's companion would re-create it under the children already running in its
  # namespace and cut them off, and the donor has to be re-created: its labels and its
  # firewall carry its children's routes and ports. So the whole stack goes round, the
  # new child with it, the way `redeploy_netns_stack/2` replaces one.
  #
  # Refused while anything in the stack is being driven, like any companion release.
  # Companions besides the donor are refused rather than dropped: a stack release has
  # no place for them.
  defp plan_stack_with_member(%Deployment{} = donor, companions) do
    case Enum.reject(companions, &(&1.id == donor.id)) do
      [] ->
        steps = netns_stack_steps(donor)

        with :ok <- ensure_none_in_flight([donor | Netns.children(donor)]),
             :ok <- refuse_stranded(donor, steps) do
          Releases.plan_release(donor, steps)
        end

      others ->
        {:error, {:companions_beside_running_netns_donor, Enum.map(others, & &1.id)}}
    end
  end

  # The donor of a netns child, when it has a container to replace.
  defp running_netns_donor(%Deployment{network_parent_id: nil}), do: nil

  defp running_netns_donor(%Deployment{} = app) do
    case Netns.donor(app) do
      %Deployment{external_id: id} = donor when is_binary(id) -> stack_donor(donor)
      _none -> nil
    end
  end

  # Every image is pulled before the first companion is re-created, so an app whose
  # image cannot be pulled fails the release while its companions still run the
  # containers they had.
  defp plan_companion_release(%Deployment{} = app, companions, replaced, opts) do
    all_companions = companion_set(app, companions)
    {preparing, reaching} = Stalwart.release_steps(app.id)

    steps =
      (prepare_steps() ++
         member_steps(all_companions ++ [app]) ++
         preparing ++
         Enum.flat_map(all_companions, &dependency_steps(app, &1)) ++
         workload_steps() ++
         name_steps() ++
         reachability_steps() ++
         reaching ++
         Keyword.get(opts, :set_up, []) ++
         Enum.map(replaced, &remove_replaced_step/1) ++
         verify_steps())
      |> await_health_for(opts[:await_health_ms])

    plan = opts[:plan] || if(replaced == [], do: %{}, else: %{"kind" => "replace"})

    with :ok <- ensure_none_in_flight([app | all_companions] ++ replaced),
         :ok <- refuse_stranded(app, steps) do
      Releases.plan_release(app, steps, plan: plan)
    end
  end

  defp await_health_for(steps, nil), do: steps

  defp await_health_for(steps, timeout_ms) do
    for step <- steps do
      if step.type == :await_health,
        do: put_in(step.resource_handle["timeout_ms"], timeout_ms),
        else: step
    end
  end

  # Only the check of the new app's URL comes after these, and that rolls nothing back.
  defp remove_replaced_step(%Deployment{} = replaced) do
    %{
      stage: :removal,
      type: :remove_replaced_app,
      resource_handle: %{
        "deployment_id" => replaced.id,
        "app" => with_associations(replaced).app_template.name
      }
    }
  end

  # Refuses to plan while ANY deployment this release would drive is already being
  # driven by another one.
  #
  # `releases_one_active_per_deployment` covers `releases.deployment_id` and stops there,
  # so it never sees a companion — those are named by a step's
  # `resource_handle["deployment_id"]`. Nothing else checked, and the gap is not exotic:
  # "deploy the VPN donor, then deploy an app behind it before the donor's release has
  # finished" is the ordinary flow, and `netns_donor_companions/1` resolves that donor
  # into the second release's set automatically. Both sagas would then call
  # `orchestrator.deploy` for it, both would write its `external_id`, and a rollback of
  # either would undeploy the container the other had just created.
  #
  # The app is checked with the same query rather than leaning on the index: the index
  # cannot see the case where the in-flight release names it as a COMPANION.
  #
  # A typed error, never a raise — `Adoption.adopt/2` has used exactly this guard, in
  # exactly this shape, since before the saga had a second entry point.
  defp ensure_none_in_flight(deployments) do
    Enum.reduce_while(deployments, :ok, fn deployment, :ok ->
      with :ok <- refuse_while_moving(deployment),
           nil <- Releases.active_release_driving(deployment.id) do
        {:cont, :ok}
      else
        {:error, _moving} = refused -> {:halt, refused}
        _release -> {:halt, {:error, {:release_in_flight, deployment.id}}}
      end
    end)
  end

  # Every deployment that must be up before the app: its netns donor, plus whatever the
  # caller named. De-duplicated BY ID, and this is the only place that can be — the donor
  # and the caller's list are only visible together here.
  #
  # The dedup is load-bearing, not defensive. A compose bundle where gluetun is both the
  # namespace donor and an explicit companion (`deploy_release/2` from the wizard's
  # compose path) otherwise yields two `:dependency_container` steps for one deployment.
  # Both write `external_id`, so only the second is compensatable and the first container
  # is orphaned — or the second collides on `service_name/2` and fails a release that
  # should have succeeded.
  #
  # This lived as a comment on `netns_donor_companions/1` claiming the set WAS
  # de-duplicated while nothing on the path did it. Enforcing it here means every caller
  # gets it, rather than each one having to remember not to pass the donor through.
  defp companion_set(%Deployment{} = app, companions) do
    (netns_donor_companions(app) ++ companions)
    |> Enum.uniq_by(& &1.id)
  end

  @doc """
  Does this deployment answer to a name of its OWN? Distinct from `routed?/1`, and
  the distinction is the netns donor: a name is a property of the deployment that
  holds it, while reachability is a property of the container Traefik can resolve,
  and for a tunneled stack those are two different deployments.
  """
  def own_domain?(%Deployment{domain: domain}), do: is_binary(domain) and domain != ""

  @doc """
  Does traffic from the proxy reach this deployment? The ONE definition of "routed",
  read by `ReleaseFacts` and by anything else that has to agree with it.

  A donor with routed children is routed even with no domain of its own — the ordinary
  gluetun shape, where every name in the stack belongs to a child. `SpecBuilder` emits
  `traefik.enable` and puts such a donor on a route network, because a
  child has no endpoint for Traefik to discover and its route resolves to the DONOR's
  address.
  """
  def routed?(%Deployment{} = deployment) do
    own_domain?(deployment) or carries_child_routes?(deployment)
  end

  @doc """
  True when a routed child's public path runs through this deployment's container, so
  the donor holds a route network endpoint that is not its own route. See
  `Homelab.Deployments.Netns`. Reads preloaded `:network_children` when present.
  """
  def carries_child_routes?(%Deployment{} = deployment),
    do: Enum.any?(Netns.children(deployment), &routes_via_donor?/1)

  # `Access.proxy_mode?/1` reads the template, and a caller's preloaded
  # `:network_children` is not guaranteed to carry one — `Repo.preload/2` on an
  # already-loaded association is a no-op, so this is only a cost when it is needed.
  # Short-circuits on `own_domain?/1`, which is a plain field read.
  defp routes_via_donor?(%Deployment{} = child),
    do: own_domain?(child) and Access.proxy_mode?(Repo.preload(child, :app_template))

  # Every planner emits the same stages; each handler's `skip?/2` decides at runtime
  # whether its step acts.

  # The proxy has to exist before anything that routes through it, and the credentials
  # before the containers that consume them. Public for `Adoption`, the third planner.
  @doc false
  def prepare_steps do
    [
      %{stage: :prepare, type: :ensure_ingress_proxy, resource_handle: %{}},
      %{stage: :prepare, type: :provision_credentials, resource_handle: %{}}
    ]
  end

  # One companion: bring it up, wait for it, then reconcile the app's credentials
  # against it.
  defp dependency_steps(%Deployment{} = app, %Deployment{} = companion) do
    [
      %{
        stage: :dependencies,
        type: :dependency_container,
        resource_handle: %{"deployment_id" => companion.id}
      },
      %{
        stage: :dependencies,
        type: :await_health,
        resource_handle: %{"deployment_id" => companion.id}
      },
      # Before the app starts, so it never boots against a database that is not there.
      %{
        stage: :dependencies,
        type: :ensure_databases,
        resource_handle: %{"deployment_id" => companion.id}
      }
    ] ++ datastore_grant_steps(app, companion)
  end

  # The release's own workload. The database step covers a datastore deployed on its
  # own — the companion case is handled in `dependency_steps/2` — and skips itself for
  # every deployment that is not one.
  defp workload_steps do
    [
      %{stage: :workload, type: :app_container, resource_handle: %{}},
      %{stage: :workload, type: :await_health, resource_handle: %{}},
      %{stage: :workload, type: :ensure_databases, resource_handle: %{}}
    ]
  end

  # Datastores first, everything else after, each group keeping its original order.
  #
  # A netns stack has no companion mechanism to lean on: `dependency_steps/2` deploys an
  # app's datastore and awaits it healthy BEFORE the app, but that shape applies to
  # companions, and a datastore sharing a donor's namespace is a child like any other.
  # Children were planned in whatever order they were read, so a Postgres could be
  # created after the Sonarr that needs it — and a `-arr` app that cannot reach its
  # database on boot does not wait, it fails.
  #
  # Ordering here rather than in `namespace_steps/1` because it is a property of the SET:
  # every datastore's create/health/`ensure_databases` completes before the first
  # consumer is created, which is also what makes auto-created databases arrive in time
  # to be used. Within each group the read order stands, so a stack with one datastore
  # gets the obvious plan and nothing else moves.
  defp infrastructure_first(children) do
    {datastores, rest} = Enum.split_with(children, &datastore?/1)
    datastores ++ rest
  end

  defp datastore?(%Deployment{} = deployment) do
    case Access.effective_image(deployment) do
      image when is_binary(image) -> Datastore.Engine.supported_image?(image)
      _ -> false
    end
  end

  # What every container a release deploys needs before anything is stopped or replaced: its
  # image, which the container step then deploys (`ReleaseSteps.PullImage`), and its route
  # network with Traefik on it (`ReleaseSteps.EnsureRouteNetwork`), so that a container
  # with a route starts with both ends of it in place. All the images come first.
  defp member_steps(members) do
    Enum.map(members, &pull_image_step/1) ++ Enum.map(members, &route_network_step/1)
  end

  defp pull_image_step(%Deployment{} = member) do
    %{stage: :prepare, type: :pull_image, resource_handle: %{"deployment_id" => member.id}}
  end

  # Public (but undocumented) for `Adoption`, the third planner.
  @doc false
  def route_network_step(%Deployment{} = member) do
    %{
      stage: :prepare,
      type: :ensure_route_network,
      resource_handle: %{"deployment_id" => member.id}
    }
  end

  # One container living in the donor's namespace, created after the donor exists
  # because the donor's container id is part of the child's create payload.
  defp namespace_steps(%Deployment{} = child) do
    [
      %{
        stage: :namespace,
        type: :netns_child_container,
        resource_handle: %{"deployment_id" => child.id}
      },
      %{
        stage: :namespace,
        type: :await_health,
        resource_handle: %{"deployment_id" => child.id}
      },
      # A datastore is a datastore wherever it lives, and one behind a VPN donor is an
      # ordinary shape — a Postgres in a media stack, reached over the donor's address.
      #
      # This was the one release shape that planned no `:ensure_databases` at all. The
      # other two both do: `workload_steps/0` for a datastore deployed on its own, and
      # `dependency_steps/2` for one deployed as an app's companion. A stack release is
      # anchored on the DONOR, so the workload step targeted gluetun — which is not a
      # datastore, so it skipped, correctly and uselessly — while the child that actually
      # declared `HOMELAB_DATABASES` was never named by a step that could read it.
      #
      # The operator-visible symptom is the worst kind: `HOMELAB_DATABASES` set correctly,
      # a green release every time, and a database that never appears. `skip?/2` makes
      # this free for every child that is not a datastore.
      %{
        stage: :namespace,
        type: :ensure_databases,
        resource_handle: %{"deployment_id" => child.id}
      }
    ]
  end

  # Claiming a NAME: the local `Domain` row and the A records that resolve it. `handle`
  # targets them; an empty handle means the release's own deployment.
  defp name_steps(handle \\ %{}) do
    [
      %{stage: :naming, type: :sync_domain, resource_handle: handle},
      %{stage: :naming, type: :publish_dns, resource_handle: handle}
    ]
  end

  # Granting REACHABILITY: attaching the workload to its route network so Traefik can
  # resolve it. The condition is `PublishIngress.skip?/2`.
  defp reachability_steps do
    [%{stage: :reachability, type: :publish_ingress, resource_handle: %{}}]
  end

  # The tail of a routed release, all of it after the app is healthy: claim the name
  # locally, publish it to DNS, grant reachability, then CHECK it.
  #
  # Ordered so nothing advertises a name before something answers to it, and so
  # compensation (which walks descending) severs reachability first, then DNS, then the
  # row. The verification is last because it is the only step that observes the result of
  # all three rather than performing one of them.
  #
  # Public (but undocumented) for `Adoption`, the third planner.
  @doc false
  def ingress_steps do
    name_steps() ++ reachability_steps() ++ verify_steps()
  end

  # Does the URL answer? `handle` targets one deployment, so each netns child checks the
  # name it holds rather than the donor that serves it.
  defp verify_steps(handle \\ %{}) do
    [%{stage: :verification, type: :verify_public_url, resource_handle: handle}]
  end

  # Reconciles the app's credentials against a datastore companion, AFTER that companion
  # is healthy and BEFORE the app starts. See `Datastore.Grants`.
  defp datastore_grant_steps(%Deployment{} = app, %Deployment{} = companion) do
    [
      %{
        stage: :dependencies,
        type: :ensure_datastore_grants,
        resource_handle: %{
          "deployment_id" => companion.id,
          "app_deployment_id" => app.id
        }
      }
    ]
  end

  # A netns child's donor is a dependency in the strictest sense: the child's create
  # payload contains the donor's CONTAINER ID, so the donor must exist and be running
  # first. The saga already expresses exactly this — companions are deployed and awaited
  # healthy before the app — so the donor is prepended to the companion list rather than
  # needing an ordering mechanism of its own.
  #
  # NOT de-duplicated on its own — `companion_set/2` owns that, because dedup can only
  # happen where the donor and the caller's companions are combined.
  defp netns_donor_companions(%Deployment{network_parent_id: nil}), do: []

  defp netns_donor_companions(%Deployment{} = app) do
    case Netns.donor(app) do
      nil -> []
      donor -> [donor]
    end
  end

  @doc """
  Re-drives a whole network-namespace stack: every member's image is pulled and its spec
  checked, the previous donor and children are set aside, then the donor is re-created,
  then every container living in its namespace. The previous containers are removed once
  all of them are proven; a failure before that brings the previous stack back.

  This is the cascade sharing a namespace costs. Re-creating the donor mints a NEW
  container id, and each child's `NetworkMode` still names the old one — Docker will not
  start such a container at all ("cannot join network of a non running container"), so
  the children are not merely stale, they are dead until re-created against the new id.

  So: any change that re-creates the donor — including a change to a CHILD's route,
  since a child's Traefik labels live on the donor — has to re-create the children too.
  Callers pass any member of the stack; the donor is resolved from it.

  A plain config change on a child (env, volumes) does not go through here: it does not
  touch the donor, so `reconverge_release/1` is both sufficient and much cheaper.

  `opts[:plan]` is stored on the release verbatim. Callers use it to say WHY the stack
  is going round — the Releases tab renders `plan["kind"]` as a badge — because the step
  list cannot tell a config save apart from the reconciler re-creating a stale child.
  """
  def redeploy_netns_stack(%Deployment{} = deployment, opts \\ []) do
    donor = deployment |> stack_anchor() |> stack_donor()

    steps = netns_stack_steps(donor)

    # Settled first: the newest plan wins.
    #
    # There was no guard here at all before — a second save while the stack was still
    # going round collided on `releases_one_active_per_deployment` inside `plan_release/3`,
    # which surfaced to the operator as a raw constraint error on a form that had already
    # saved their edit.
    #
    # The rows are left as they are, naming the containers still running. See
    # `reconverge_release/1`.
    with :ok <- supersede_or_refuse(donor, steps),
         {:ok, release} <- Releases.plan_release(donor, steps, Keyword.take(opts, [:plan])) do
      ReleaseRunner.enqueue_or_log(release)
      {:ok, release}
    end
  end

  # The donor a stack release is anchored on, from any member of the stack.
  defp stack_anchor(%Deployment{} = deployment), do: Netns.donor(deployment) || deployment

  # Children carry their templates: `carries_child_routes?/1` reads each child's
  # effective exposure, and a shallow preload would make that one query per child.
  defp stack_donor(%Deployment{} = donor) do
    Repo.preload(donor, [:tenant, :app_template, network_children: [:app_template, :tenant]],
      force: true
    )
  end

  # Every step a stack release takes, anchored on the donor.
  #
  # The stack is replaced as one unit. Every member's image is pulled and every
  # member's container is set aside (`SetAsideStack`, which first checks that every
  # member's spec builds) before the donor's replacement is created; the previous
  # containers are removed (`RemovePreviousStack`) only once the donor and every child
  # are proven. Re-creating the donor cuts the running children off from its namespace,
  # so a failure anywhere before that point brings the whole previous stack back, donor
  # first, rather than leaving some children on a donor that is gone.
  #
  # A child the operator stopped is not a member: it has no container to replace, and
  # creating one would start what the operator stopped. Starting it later deploys it on
  # its own into the donor's namespace as it is then (`start_deployment/1`).
  defp netns_stack_steps(%Deployment{} = donor) do
    children =
      donor
      |> Netns.children()
      |> Enum.reject(&Deployment.operator_stopped?/1)
      |> infrastructure_first()

    # Each child's OWN name and URL: the donor carries its Traefik labels, but the name
    # being served belongs to the child.
    child_name_steps =
      Enum.flat_map(children, &name_steps(%{"deployment_id" => &1.id}))

    child_verify_steps =
      Enum.flat_map(children, &verify_steps(%{"deployment_id" => &1.id}))

    # Ingress LAST, after the children exist.
    #
    # The donor's Traefik labels serve the CHILDREN's routes — that is the whole reason
    # a child's route change re-creates the donor. Publishing before the children were
    # (re)created advertised every one of those routes to a namespace holding nothing
    # yet, so the window between "donor healthy" and "last child healthy" served 502s on
    # names that had been working a moment earlier. The proxy still goes first: it is a
    # precondition, not an advertisement.
    # Every member's image is pulled before the donor is touched. Re-creating the donor
    # cuts the running children off from its namespace, so a child image that cannot be
    # pulled has to fail the release while the old donor and children still run.
    prepare_steps() ++
      member_steps([donor | children]) ++
      [set_aside_step(donor, children)] ++
      workload_steps() ++
      Enum.flat_map(children, &namespace_steps/1) ++
      [%{stage: :namespace, type: :remove_previous_stack, resource_handle: %{}}] ++
      name_steps() ++
      child_name_steps ++
      reachability_steps() ++
      verify_steps() ++ child_verify_steps
  end

  @doc "What `plan.kind` says on a release that moves a running app onto its route network."
  def route_move_kind, do: @route_move_kind

  @doc """
  Plans and enqueues the release that moves a running deployment onto its route network
  (`Homelab.Deployments.RouteMove`): its container is replaced by one built from the same
  configuration, running the same image.

  A netns donor goes round with its children, as in any stack release
  (`redeploy_netns_stack/2`), and an app on its own is replaced as a stack of one, so in
  both cases the previous containers are kept until Traefik gets an answer from the new
  ones (`ReleaseSteps.VerifyRoute`) and come back when it does not.

  The name, its DNS records and its certificate are not touched: nothing about them
  changes. Refuses while anything it would replace is in another release, or being stopped,
  restarted or removed (`{:operator_action, id}`), and once the operator has stopped it.

  No other release takes over from it: every other plan for the deployment, or for anything
  in its namespace, is refused with `{:moving_to_own_network, id}` until it has ended.
  Nothing but this release knows how to give back the container it set aside.
  """
  @spec plan_route_move(Deployment.t()) :: {:ok, Release.t()} | {:error, term()}
  def plan_route_move(%Deployment{} = deployment) do
    deployment = stack_donor(deployment)

    with :ok <- refuse_stranded(deployment, route_move_steps(deployment)),
         {:ok, release} <- Hold.locked(fn -> plan_route_move_of(deployment.id) end) do
      ReleaseRunner.enqueue_or_log(release)
      {:ok, release}
    end
  end

  # Read again under the lock: a Stop may have ended since the caller read the deployment.
  defp plan_route_move_of(deployment_id) do
    deployment = deployment_id |> get_deployment!() |> stack_donor()
    members = [deployment | Netns.children(deployment)]

    with :ok <- refuse_operator_action(deployment, members),
         :ok <- ensure_none_in_flight(members) do
      Releases.plan_release(deployment, route_move_steps(deployment),
        plan: %{"kind" => @route_move_kind}
      )
    end
  end

  defp refuse_operator_action(%Deployment{} = deployment, members) do
    acting = Enum.find(members, &OperatorAction.running?(&1.id))

    cond do
      acting -> {:error, {:operator_action, acting.id}}
      Deployment.operator_stopped?(deployment) -> {:error, {:stopped_by_operator, deployment.id}}
      true -> :ok
    end
  end

  @doc """
  Ends a release that got stuck: `Releases.abandon_release/2`, which touches nothing on the
  host, for every kind but a move onto a route network.

  A move may have set the app's container aside, and no later release can bring that back,
  so an abandoned move is rolled back instead. It starts at the end of the step its runner
  is in, or, when no runner has it, with the job enqueued here. What it goes by was read
  from Docker by the release itself, minutes before.

  Returns `{:ok, release}`, or `{:noop, release}` when it had ended already or, for a move,
  is being rolled back.
  """
  @spec abandon_release(Release.t(), keyword()) :: {:ok, Release.t()} | {:noop, Release.t()}
  def abandon_release(%Release{} = release, opts \\ []) do
    if route_move?(release),
      do: undo_route_move(release, opts[:by]),
      else: Releases.abandon_release(release, opts)
  end

  defp undo_route_move(release, by) do
    note = "The move was abandoned#{if by, do: " by #{by}"}."

    with {:ok, abandoned} <-
           Releases.transition_release(release, :rolling_back, [:planning, :provisioning],
             error: note
           ) do
      ReleaseRunner.enqueue_or_log(abandoned)
      {:ok, abandoned}
    end
  end

  @doc "Whether `release` moves a running app onto its route network (`plan_route_move/1`)."
  @spec route_move?(Release.t()) :: boolean()
  def route_move?(%Release{} = release), do: kind(release) == @route_move_kind

  @doc """
  Why something asked of an app was refused with `{:moving_to_own_network, id}`, as a
  sentence.
  """
  @spec moving_message() :: String.t()
  def moving_message do
    "HIAB is moving it to another network and restarts it for that. " <>
      "Try again once Settings › Infrastructure no longer shows it as moving."
  end

  @doc """
  Whether a release has this deployment's workload in its hands: it holds a lease, or it set
  the previous container aside and has not finished with it. The second outlives the first:
  a release interrupted by a crash has no lease until it is resumed, with the container
  still stopped. Whatever happens to the workload meanwhile is the release's doing, and its
  route is the release's to grant or cut.
  """
  @spec held_by_release?(term()) :: boolean()
  def held_by_release?(deployment_id) do
    case Releases.active_release_driving(deployment_id) do
      nil ->
        false

      release ->
        Releases.lease_active?(release, DateTime.utc_now()) or
          SetAsideStack.swapping?(release)
    end
  end

  defp route_move_steps(%Deployment{} = deployment) do
    steps =
      if Netns.donor?(deployment),
        do: netns_stack_steps(deployment),
        else: single_stack_steps(deployment)

    steps
    |> Enum.reject(&(&1.stage in [:naming, :reachability, :verification]))
    |> Enum.flat_map(&route_move_step(&1, deployment))
  end

  # How long a move waits for a container to be up, and then for its routes to answer. Long,
  # because an app that is given up on is restarted a second time and has not moved.
  defp route_move_timeout_ms,
    do: Application.get_env(:homelab, :route_move_timeout_ms, 300_000)

  # An app that shares its namespace with nothing, replaced the way a stack is.
  defp single_stack_steps(%Deployment{} = deployment) do
    prepare_steps() ++
      member_steps([deployment]) ++
      [set_aside_step(deployment, [])] ++
      workload_steps() ++
      [%{stage: :workload, type: :remove_previous_stack, resource_handle: %{}}]
  end

  # Nobody asked for this release, so it keeps the version that runs, leaves an app the
  # operator stopped alone, and removes nothing before the new route is known to work.
  defp route_move_step(%{type: :pull_image} = step, _deployment),
    do: [put_in(step.resource_handle["keep_running"], true)]

  # What works is recorded last before anything stops working.
  defp route_move_step(%{type: :set_aside_stack} = step, deployment) do
    [
      %{
        stage: step.stage,
        type: :record_routes,
        resource_handle: Map.put(step.resource_handle, "deployment_id", deployment.id)
      },
      put_in(step.resource_handle["refuse_stopped"], true)
    ]
  end

  defp route_move_step(%{type: :remove_previous_stack} = step, deployment) do
    [
      %{
        stage: step.stage,
        type: :verify_route,
        resource_handle: %{
          "deployment_id" => deployment.id,
          "timeout_ms" => route_move_timeout_ms()
        }
      },
      step
    ]
  end

  defp route_move_step(%{type: type} = step, _deployment)
       when type in [:app_container, :netns_child_container, :await_health],
       do: [put_in(step.resource_handle["timeout_ms"], route_move_timeout_ms())]

  defp route_move_step(step, _deployment), do: [step]

  # The members in the order the release deploys them, donor first. See `SetAsideStack`.
  defp set_aside_step(%Deployment{} = donor, children) do
    %{
      stage: :workload,
      type: :set_aside_stack,
      resource_handle: %{"deployment_ids" => Enum.map([donor | children], & &1.id)}
    }
  end

  @doc """
  Re-drives the stack that governs `deployment` by planning a FRESH release and
  enqueuing it. Works from any member of the stack — the app or one of its
  companions: it resolves the driving release, rebuilds the app + companion set
  from that release's steps, and re-runs `deploy_release/2`.

  Refuses with `{:error, :release_active}` while a release is still in flight —
  the one-active-per-deployment constraint would reject a new plan, and
  re-driving a live release would race the running saga. When there is no prior
  release, deploys the single deployment standalone.

  A member of a network-namespace group goes round as a GROUP, through
  `redeploy_netns_stack/1`. Re-creating any member mints a container id the others are
  pinned to, so re-running a donor alone leaves its children naming a container that no
  longer exists, and re-running a child alone does the same to its siblings.
  """
  def redeploy(%Deployment{} = deployment) do
    release = Releases.driving_release(deployment.id)

    cond do
      release && not Release.terminal?(release) -> active_refusal(release, deployment)
      netns_member?(deployment) -> redeploy_netns_stack(deployment)
      is_nil(release) or replaced_by?(release, deployment) -> deploy_standalone(deployment)
      true -> replay(release)
    end
  end

  defp active_refusal(release, deployment) do
    if route_move?(release),
      do: {:error, {:moving_to_own_network, deployment.id}},
      else: {:error, :release_active}
  end

  # Whether `release` was to put another app in this one's place. Replaying it would delete
  # the app that is to be redeployed.
  defp replaced_by?(%Release{steps: steps}, %Deployment{id: id}) do
    Enum.any?(
      steps,
      &(&1.type == :remove_replaced_app and &1.resource_handle["deployment_id"] == id)
    )
  end

  defp netns_member?(%Deployment{} = deployment),
    do: Netns.child?(deployment) or Netns.donor?(deployment)

  defp deploy_standalone(deployment), do: deploy_release(get_deployment!(deployment.id))

  # The same app and companion set the prior release drove, planned afresh. An app that
  # release was to replace and that is still there is replaced by this one.
  defp replay(%Release{} = release) do
    app = get_deployment!(release.deployment_id)

    companions =
      release.steps
      |> Enum.filter(&(&1.type == :dependency_container))
      |> Enum.map(&get_in(&1.resource_handle, ["deployment_id"]))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.map(&get_deployment!/1)

    replaced =
      for %{type: :remove_replaced_app, resource_handle: %{"deployment_id" => id}} <-
            release.steps,
          {:ok, deployment} <- [get_deployment(id)],
          do: deployment

    deploy_release(app, companions, replacing: replaced)
  end

  @doc """
  Re-drives ONE deployment through the release saga after its configuration changed:
  plans the lifecycle backbone with no companions against the row as it now stands,
  and enqueues `ReleaseRunner`.

  This is what a config save runs. It replaces `recreate_deployment/1` on that path,
  which called `start_deployment/1` synchronously inside the LiveView process — the
  container was replaced correctly, but with none of the saga around it: no health gate,
  no ingress-after-healthy, no rollback, no in-flight guard, and no `Release` row, so a
  version bump or a network edit left the Releases tab showing nothing at all. The edits
  that reach here are not small (image, network mode, published ports, routed port,
  domain and its Traefik labels), and the imperative path applied every one of them with
  no way to see what happened or to undo it.

  ## Why the companions are left alone

  Deliberately NOT `redeploy/1`, which resolves the driving release, pulls the companion
  set out of its `:dependency_container` steps and re-creates those too. That is right
  for "re-run this deploy from the start" — it is what the button means — and wrong for
  a config save: bumping an app's image tag would recreate the Postgres behind it,
  minting a new container id and taking the datastore down for a change that never
  touched it.

  So the step list is `plan_deploy_release/3`'s with the companion block omitted. The
  ingress steps ARE included: a config save is the operation most likely to move a
  route, and the labels that serve it live on the container this release replaces.

  A companion that must come along is not silently skipped — it is refused. A netns
  child's donor, or anything else the saga would have to bring up first, is caught by
  `ensure_none_in_flight/1` if it is mid-release, and by `SpecBuilder.build/1` at
  `DeployContainer` if it is absent. Neither is a case this function can quietly get
  wrong; both surface as a failed step with the reason on it.

  A netns donor takes its whole stack round (`redeploy_netns_stack/2`), whatever changed:
  re-creating it mints a container id its children are pinned to, so replacing it alone
  leaves every one of them unable to start. A child's env or volumes replace only the
  child. Its routes live on the donor's labels, so a caller that changes those calls
  `redeploy_netns_stack/2` itself.

  Returns `{:ok, release}`, or `{:error, {:release_in_flight, id}}` when something is
  already driving this deployment. The refusal matters on this path specifically: the
  caller has ALREADY persisted the new config by the time it gets here, so the row and
  the running container disagree until a release applies it. Callers say exactly that
  rather than reporting a failed save.
  """
  def reconverge_release(%Deployment{} = deployment) do
    if Netns.donor?(deployment),
      do: redeploy_netns_stack(deployment, plan: %{"kind" => "reconfigure"}),
      else: plan_replace_release(deployment, "reconfigure")
  end

  # One deployment's container replaced from its row, with no companions: what a config
  # save and a Start both plan. `kind` is the Releases tab's badge.
  defp plan_replace_release(%Deployment{} = deployment, kind) do
    deployment = with_associations(deployment)
    {preparing, reaching} = Stalwart.release_steps(deployment.id)

    steps =
      prepare_steps() ++
        member_steps([deployment]) ++
        preparing ++
        workload_steps() ++
        name_steps() ++
        reachability_steps() ++
        reaching ++
        verify_steps()

    plan_and_enqueue(deployment, steps, kind)
  end

  # The row is not reset. Until `DeployContainer` replaces the container, the old one
  # is still the one running, and a release that fails before that point (a pull that
  # fails, a spec that will not build) leaves it running. The row has to keep naming
  # it, or the deployment reads as failed with no container while it serves.
  defp plan_and_enqueue(%Deployment{} = deployment, steps, kind) do
    with :ok <- supersede_or_refuse(deployment, steps),
         {:ok, release} <- Releases.plan_release(deployment, steps, plan: %{"kind" => kind}) do
      ReleaseRunner.enqueue_or_log(release)
      {:ok, release}
    end
  end

  @kinds_never_handed_over ["adoption", "reclaim", "replace"]

  # Clears the way for a release anchored on `anchor_id`: the newest plan wins, so an
  # in-flight release for the same anchor is handed over rather than blocking the save.
  #
  # This replaced a flat refusal, which made the LAST save the one that lost — you
  # changed the image, changed your mind about the port before the first release had
  # finished, and the port edit was persisted but never applied. Nothing said so
  # afterwards either: the row and the running container simply disagreed until someone
  # pressed the button again.
  #
  # Five cases still refuse, and none is a config save racing itself:
  #
  #   * A release anchored on a DIFFERENT deployment that names this one as a companion
  #     — the "app + its datastore" shape. Superseding it would abandon the app's deploy
  #     halfway through because somebody edited the datastore's env, and the new release
  #     covers only the datastore, so nothing would ever finish the app. The narrower
  #     operation must not cancel the wider one.
  #
  #   * An ADOPTION. Its steps move data (`migrate_copy`, `verify_integrity`,
  #     `backup_verify`), and standing one down mid-walk leaves a copy half-made that a
  #     fresh container would then be pointed at. `abandon_release/2` makes the same
  #     argument about not acting on a plan you have stopped believing.
  #
  #   * A RECLAIM (`reclaim_release/1`). Until its `:await_swarm_tasks` step has run,
  #     the deployment's Swarm task may be alive, and a release that took over would deploy a
  #     second container onto the same named volumes beside it, or never remove the
  #     service at all.
  #
  #   * A REPLACE (`deploy_release/3` with `:replacing`). Its last steps delete the apps it
  #     replaced, and a release that took over would leave them running beside the new ones.
  #
  #   * A MOVE onto a route network (`plan_route_move/1`), refused with a reason of its own
  #     because nobody asked for that release. It may have set the app's only container
  #     aside, and one interrupted there has no runner until it is resumed.
  #
  # A release that is `:rolling_back` refuses too: it has to be left alone to finish
  # undoing itself, and `supersede_release/1` does not move it (`Releases.supersedable?/1`).
  #
  # The stranded check (`refuse_stranded/2`) runs after those refusals and before the
  # hand-over, so a plan it refuses supersedes nothing.
  defp supersede_or_refuse(%Deployment{id: anchor_id} = anchor, steps) do
    with :ok <- refuse_while_moving(anchor),
         release = Releases.active_release_driving(anchor_id),
         :ok <- handover_refusal(release, anchor_id),
         :ok <- refuse_stranded(anchor, steps),
         do: hand_over(release, anchor_id)
  end

  # Refuses a plan that would deploy a deployment stranded on Swarm (`Reclaim.stranded_among/1`):
  # its container would run beside the Swarm task on the same named volumes, because
  # nothing in an Engine release removes a Swarm service. Every planner in this module
  # asks this before it plans, once nothing in flight refuses it: a config save and a Start
  # (`plan_and_enqueue/3`), a stack (`redeploy_netns_stack/2`, `plan_stack_with_member/2`)
  # and a deploy with companions (`plan_companion_release/2`), which `redeploy/1` replays.
  #
  # The deployments a plan deploys are its anchor and every deployment its steps name. One
  # whose Swarm service the plan itself removes (a Reclaim's `:remove_swarm_service`) is
  # the exception: that plan is the way off Swarm.
  #
  # `{:error, {:stranded_on_swarm, deployment_id, service_id}}` for the first stranded one;
  # `{:error, {:swarm_check_failed, reason}}` when the daemon could not answer.
  defp refuse_stranded(%Deployment{} = anchor, steps) do
    removed =
      for %{type: :remove_swarm_service, resource_handle: %{"service_id" => id}} <- steps,
          do: id

    ids = Enum.uniq([anchor.id | Enum.flat_map(steps, &step_deployment_ids/1)])

    deployed =
      from(d in Deployment, where: d.id in ^ids and not is_nil(d.external_id))
      |> Repo.all()
      |> Enum.reject(&(&1.external_id in removed))

    case Reclaim.stranded_among(deployed) do
      {:ok, []} ->
        :ok

      {:ok, [%{deployment: deployment, service_id: service_id} | _]} ->
        {:error, {:stranded_on_swarm, deployment.id, service_id}}

      {:error, reason} ->
        {:error, {:swarm_check_failed, reason}}
    end
  end

  defp step_deployment_ids(%{resource_handle: %{"deployment_id" => id}}), do: [id]
  defp step_deployment_ids(%{resource_handle: %{"deployment_ids" => ids}}), do: ids
  defp step_deployment_ids(_step), do: []

  # Same anchor: refused for the kinds that are never handed over, and for a release that
  # can no longer be superseded.
  defp handover_refusal(nil, _anchor_id), do: :ok

  defp handover_refusal(%{deployment_id: anchor_id} = release, anchor_id) do
    if kind(release) in @kinds_never_handed_over or not Releases.supersedable?(release),
      do: {:error, {:release_in_flight, anchor_id}},
      else: :ok
  end

  # A different anchor — this deployment is a COMPANION in somebody else's release.
  defp handover_refusal(_other, anchor_id), do: {:error, {:release_in_flight, anchor_id}}

  # This plan replaces that one, so hand the deployment over.
  defp hand_over(nil, _anchor_id), do: :ok

  defp hand_over(release, anchor_id) do
    case Releases.supersede_release(release) do
      {:ok, _superseded} ->
        :ok

      # It settled on its own between the read and the write. Terminal means the way is
      # clear anyway; still-active means it moved to `:rolling_back`, which has to be
      # left alone to finish undoing itself.
      {:noop, %{status: status}} ->
        if status in Release.active_statuses(),
          do: {:error, {:release_in_flight, anchor_id}},
          else: :ok
    end
  end

  defp kind(%{plan: plan}) when is_map(plan), do: Map.get(plan, "kind")
  defp kind(_release), do: nil

  defp do_deploy(deployment) do
    ensure_traefik_if_needed(deployment)

    # The route network first, as a release does it: a donor's firewall rules are built
    # from its subnet.
    built =
      with :ok <- Stalwart.ready_to_run(deployment),
           :ok <- ensure_route_network(deployment),
           do: SpecBuilder.build(deployment)

    case built do
      {:ok, spec} ->
        spec = Map.put(spec, :replaces, deployment.external_id)

        case Homelab.Config.orchestrator().deploy(Stacks.label_log_lines(spec)) do
          {:ok, external_id} ->
            ActivityLog.info("deploy", "#{deployment.app_template.name} deployed", %{
              deployment_id: deployment.id,
              external_id: external_id
            })

            # Guarded: never clobber a :running/:failed the event stream may have
            # already written while deploy/1 was in flight. If it no-ops, still
            # persist the container id so reconciliation can match it later.
            case transition_status(deployment, :deploying, [:pending, :deploying],
                   external_id: external_id
                 ) do
              {:ok, _} -> :ok
              {:noop, _} -> ensure_external_id(deployment, external_id)
            end

            post_deploy_hooks(deployment)
            {:ok, get_deployment!(deployment.id)}

          {:error, reason} ->
            ActivityLog.error(
              "deploy",
              "#{deployment.app_template.name} failed: #{DeployFailure.text(reason)}",
              %{deployment_id: deployment.id}
            )

            update_status(deployment, :failed, error: DeployFailure.text(reason))
            {:error, reason}
        end

      {:error, reason} ->
        ActivityLog.error(
          "deploy",
          "#{deployment.app_template.name} spec build failed: #{inspect(reason)}",
          %{deployment_id: deployment.id}
        )

        update_status(deployment, :failed, error: inspect(reason))
        {:error, reason}
    end
  end

  @doc """
  Makes the route network of a deployment that carries a route and puts Traefik on it
  (`RouteNetwork.prepare/2`). `:ok` with nothing done for one that carries none.
  """
  @spec ensure_route_network(Deployment.t()) :: :ok | {:error, term()}
  def ensure_route_network(%Deployment{} = deployment) do
    if SpecBuilder.carries_route?(with_associations(deployment)),
      do: deployment |> RouteNetwork.name() |> RouteNetwork.prepare(),
      else: :ok
  end

  defp ensure_traefik_if_needed(%{domain: domain}) when is_binary(domain) and domain != "" do
    case ensure_proxy() do
      {:ok, :already_running} ->
        :ok

      {:ok, :started} ->
        ActivityLog.info("infrastructure", "Traefik started")

      # A catch-all, NOT just `{:error, reason}`. `ensure_traefik/0` is a `with` with no
      # `else`, so it returns whatever any clause returned — including
      # `Docker.Network.ensure/1`'s shapes. Matching only the three expected returns
      # raises `CaseClauseError`, and this call sits outside the saga runner's rescue:
      # it would propagate out of `do_deploy/1` to the controller or LiveView, failing
      # the whole deploy over a best-effort ingress step. `ensure_ingress_proxy.ex`
      # makes the same argument for the saga path.
      other ->
        ActivityLog.error("infrastructure", "Traefik failed: #{inspect(other)}")
    end
  end

  defp ensure_traefik_if_needed(_deployment), do: :ok

  # The same seam, under the same key, as the saga's `EnsureIngressProxy` step: both
  # call sites are the same question asked of the same function, and a test that drives
  # one has to be able to drive the other.
  defp ensure_proxy do
    case Application.get_env(:homelab, :ingress_proxy_ensurer) do
      fun when is_function(fun, 0) -> fun.()
      _ -> Homelab.Infrastructure.ensure_traefik()
    end
  end

  defp post_deploy_hooks(%{domain: domain} = deployment)
       when is_binary(domain) and domain != "" do
    sync_domain_records(deployment)
    create_dns_records(deployment)
  end

  defp post_deploy_hooks(_deployment), do: :ok

  @doc """
  Brings the `Domain` rows for a deployment in line with the domain it is actually
  served at: retires rows for names it no longer answers to, and creates or reclaims
  the row for its current one.

  Public because it has two callers with nothing else in common — first deploy, and
  any later edit that moves the domain or changes the exposure.
  """
  def sync_domain_records(%Deployment{domain: domain} = deployment)
      when is_binary(domain) and domain != "" do
    deployment = Repo.preload(deployment, [:app_template])

    # The EFFECTIVE exposure, not the template's. This read `app_template.exposure_mode`
    # and ignored `exposure_mode_override`, so a deployment moved to :public kept a
    # Domain row claiming it was SSO-protected.
    exposure = Access.effective_exposure(deployment) || :public

    retire_stale_domains(deployment, domain)

    case Homelab.Networking.get_domain_by_fqdn(domain) do
      {:ok, existing} ->
        # Reclaim a row that already exists for this fqdn rather than leaving it
        # pointing at whatever created it.
        _ =
          Homelab.Networking.update_domain(existing, %{
            deployment_id: deployment.id,
            exposure_mode: exposure
          })

        :ok

      {:error, :not_found} ->
        case Homelab.Networking.create_domain(%{
               fqdn: domain,
               deployment_id: deployment.id,
               exposure_mode: exposure,
               tls_status: :pending
             }) do
          {:ok, _} ->
            ActivityLog.info("domain", "Created domain record for #{domain}", %{
              deployment_id: deployment.id
            })

          {:error, reason} ->
            ActivityLog.error(
              "domain",
              "Failed to create domain for #{domain}: #{inspect(reason)}",
              %{deployment_id: deployment.id}
            )
        end
    end
  end

  # A deployment with no domain answers to no name, so every row it holds is stale.
  def sync_domain_records(%Deployment{} = deployment),
    do: retire_stale_domains(deployment, nil)

  # Domains this deployment used to answer to and no longer does. Deleted rather than
  # left orphaned: the row carries TLS state and a DNS-zone link for a name this
  # deployment is not served at any more, and `unique_constraint(:fqdn)` means it would
  # otherwise sit on that name forever, blocking a legitimate reuse.
  defp retire_stale_domains(deployment, current_fqdn) do
    deployment.id
    |> Homelab.Networking.list_domains_for_deployment()
    |> Enum.reject(&(&1.fqdn == current_fqdn))
    |> Enum.each(fn stale ->
      case Homelab.Networking.delete_domain(stale) do
        {:ok, _} ->
          ActivityLog.info("domain", "Retired domain record for #{stale.fqdn}", %{
            deployment_id: deployment.id
          })

        {:error, reason} ->
          ActivityLog.error(
            "domain",
            "Failed to retire domain #{stale.fqdn}: #{inspect(reason)}",
            %{deployment_id: deployment.id}
          )
      end
    end)
  end

  defp create_dns_records(%{domain: domain} = deployment)
       when is_binary(domain) and domain != "" do
    ip_config = detect_ip_config()

    case Homelab.Networking.ensure_deployment_dns_records(deployment, ip_config) do
      {:ok, records} when records != [] ->
        ActivityLog.info("dns", "Created #{length(records)} DNS record(s) for #{domain}", %{
          deployment_id: deployment.id
        })

      {:ok, _} ->
        :ok

      {:error, reason} ->
        ActivityLog.error(
          "dns",
          "Failed to create DNS records for #{domain}: #{inspect(reason)}",
          %{deployment_id: deployment.id}
        )
    end
  end

  defp create_dns_records(_deployment), do: :ok

  @doc """
  The address deployment DNS records point at, used for both the internal and public
  scope.

  This used to be "the first non-loopback IPv4 `:inet.getifaddrs/0` returns", which on
  any host running containers includes the daemon's own bridges — so the A record for
  every app could come out as `172.17.0.1`, an address reachable from nowhere, decided
  by interface ordering. `Networking.host_ip/0` now returns the address the operator
  chose on the DNS settings page, falling back to detection when they have not chosen.

  Public only so `ReleaseSteps.PublishDns` uses the SAME answer the imperative
  `create_dns_records/1` uses. Two copies of "which IP does this host answer on"
  drifting apart would publish one address through `deploy_now/1` and a different one
  through the saga for the same deployment.
  """
  def detect_ip_config do
    host_ip = Homelab.Networking.host_ip()
    %{internal_ip: host_ip, public_ip: host_ip}
  end
end
