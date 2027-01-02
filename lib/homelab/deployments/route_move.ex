defmodule Homelab.Deployments.RouteMove do
  @moduledoc """
  Moves running apps off the network they shared with HIAB, onto their route networks
  (`Homelab.Deployments.RouteNetwork`).

  An app deployed before route networks existed shares a network with HIAB and with every
  other routed app until it is deployed again. So does an app without any route that an
  early version deployed for its space only: it was put on that network too, and moving it
  leaves it on its space's network alone. The reconciler calls `advance/2` on every
  pass, starting with the one HIAB makes at boot, and it plans one release at a time
  (`Deployments.plan_route_move/1`) until none is left. Any other release of such an app
  moves it too, because every release builds the container for its route network.

  An app whose container lacks the SSO or LAN only check it is to have is moved like any
  other, also when the deploy that was to add the check failed. Traefik does not serve it
  (`Homelab.Deployments.SpecBuilder.unguarded_apps/2`), so its visitors lose nothing by a
  move, and a move builds the container with the check, which is what opens its route again.
  One that fails leaves the previous container as it was, still not served, and is not tried
  again by itself.

  ## What it leaves alone

  An app that is not running, stopped by its operator or not. One that is in another
  release, or stopped for a backup. One whose last move failed: such a move starts the
  previous container again, still on the network it was on, and trying again by itself would
  restart the app on every pass. It stays on the list with its reason until
  `retry_failed/0`, or until any release of it succeeds.

  Two apps in different spaces of which one names the other in its settings, and an app that
  names HIAB or a container that no app made (`Homelab.Deployments.CrossSpaceNames`, which
  says what counts). Neither end is moved, whichever comes first and whatever state either is
  in: the one that needs the other could not reach it any more, and may not even start again.
  They wait for the operator to change the settings of the one, or to deploy either by hand.

  An app whose container is on a network that a release would not put it on, because someone
  attached it by hand or the slug of its space was changed. A move would drop that network,
  and what the app is there for is not known.

  Nothing is moved before Traefik has been looked at once since HIAB started, which may
  replace it (`GatewayProvisioner.settled?/0`). No app with a route is moved while Traefik
  cannot be asked whether it answers, or is due to be replaced: every release of a routed
  app makes sure of Traefik first, and a replacement that fails cuts every app's traffic
  while it is tried.

  Nothing is moved either while the range that `HOMELAB_NETWORK_RANGE` names is not checked
  against the host, or cannot be used (`Network.settle_range/0`).

  No app with a route is moved while there are no addresses for its network in HIAB's range,
  or that cannot be told (`Network.without_room/1`). That is asked on every pass, so the moves
  go on by themselves once there are. A move that failed for it touched nothing of its app
  and does not count as failed: the app waits like the others, and is tried again a minute
  later at the earliest. On a Swarm manager Docker chooses the addresses and only says that
  it has none when it is asked for a network. Then nothing more is moved while an app is on
  the list for that failure.

  ## Where its state is

  Which network an app is on is read from Docker: its workload's Traefik label, and what is
  on the shared network. What happened to a move is read from its release. There is nothing
  else to keep, so HIAB can stop at any moment: the release is resumed like any other, and
  the next pass reads the rest again.
  """

  import Ecto.Query

  require Logger

  alias Homelab.Deployments
  alias Homelab.Deployments.{CrossSpaceNames, Deployment, Release, Releases, ReleaseStep}
  alias Homelab.Deployments.{RouteHold, RouteMoveFailure, RouteNetwork, SpecBuilder}
  alias Homelab.Docker.{KnownRoutes, Network}
  alias Homelab.Infrastructure
  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.Repo
  alias Homelab.Services.{GatewayProvisioner, Reconciler}
  alias Homelab.Settings

  @failed [:rolled_back, :rollback_failed, :failed]

  # The newest move release there was when a retry was last asked for: a move that failed
  # up to then does not hold its app back any more.
  @retried_setting "route_move_retried_release"

  # After a move that failed for want of addresses, though there seemed to be some.
  @again_after_seconds 60

  # How long a finished move stays on the list once there is nothing left to do.
  @shown_for_days 7

  @typedoc """
  Where an app stands:

    * `:failed` - its last move failed, and none is made until someone asks
    * `:moving` - its move is in progress
    * `:held` - it names something a network of its own cuts it off from, is named by an app
      of another space, or is on a network that a move would drop
    * `:deploying` - another release has it in hand, which moves it
    * `:down`, `:crashed`, `:deploy_failed` - a Start moves it. The container of the last two
      runs: Docker started it again, or a deploy put it back. On Docker Engine such an app is
      reported running once it has stayed up, and then waits for its turn
    * `:unhealthy`, `:starting` - it is moved once it is up
    * `:waiting` - it is moved as soon as those before it are
    * `:moved` - it was, in the last #{@shown_for_days} days
  """
  @type group ::
          :failed
          | :moving
          | :held
          | :deploying
          | :down
          | :crashed
          | :deploy_failed
          | :unhealthy
          | :starting
          | :waiting
          | :moved

  @groups [
    :failed,
    :moving,
    :held,
    :deploying,
    :down,
    :crashed,
    :deploy_failed,
    :unhealthy,
    :starting,
    :waiting,
    :moved
  ]

  @type entry :: %{
          deployment: Deployment.t(),
          release: Release.t() | nil,
          at: NaiveDateTime.t() | nil,
          reason: String.t() | nil
        }

  @type status :: %{required(group()) => [entry()], required(:blocked) => String.t() | nil}

  @doc """
  Plans the next move, unless one is in progress. `workloads` are the orchestrator's
  managed workloads by id, and `held` the ids of the deployments a release or a backup
  holds. An app whose move cannot be planned does not keep the others waiting.
  """
  @spec advance(%{String.t() => map()}, MapSet.t()) :: :ok
  def advance(workloads, held) do
    # With nothing to move too: the page and the log are to say at once when it is refused.
    Network.settle_range()

    case Network.workloads_on(Infrastructure.internal_network()) do
      {:ok, shared} ->
        advance(workloads, shared, held)

      {:error, reason} ->
        Logger.warning(
          "[route_move] no app moved in this pass: Docker does not say what is on " <>
            "#{Infrastructure.internal_network()}: #{inspect(reason)}"
        )
    end
  end

  defp advance(workloads, shared, held) do
    moves = latest_moves()

    groups =
      shared
      |> movable([])
      |> Enum.group_by(&group(&1, workloads, shared, moves[&1.id]))

    waiting =
      for deployment <- Map.get(groups, :waiting, []),
          not MapSet.member?(held, deployment.id),
          not tried_just_now?(moves[deployment.id]),
          do: deployment

    failed = for deployment <- Map.get(groups, :failed, []), do: moves[deployment.id]

    cond do
      waiting == [] -> :ok
      Enum.any?(Map.values(moves), &in_progress?/1) -> :ok
      # `status/0` shows the reason, for as long as it lasts.
      reason = not_yet() || docker_without_addresses(failed) -> not_moving(reason)
      true -> plan_next(waiting, CrossSpaceNames.links(Infrastructure.internal_network()))
    end
  end

  defp plan_next(_waiting, {:error, reason}) do
    Logger.warning(
      "[route_move] no app moved in this pass: Docker does not say which names the apps " <>
        "have: #{inspect(reason)}"
    )
  end

  # An app without a route goes before the others: it may be the database of one of them,
  # which finds it again once both are off the shared network.
  defp plan_next(waiting, {:ok, links}) do
    waiting
    |> Enum.reject(&Map.has_key?(links, &1.id))
    |> Enum.split_with(&SpecBuilder.carries_route?/1)
    |> case do
      {[], []} -> :ok
      {routed, []} -> plan_routed(routed)
      {_routed, unrouted} -> plan_first(unrouted)
    end
  end

  defp plan_routed(routed) do
    if reason = traefik_not_ready() do
      not_moving(reason)
    else
      case without_room(routed) do
        {[], nil} ->
          plan_first(routed)

        {short, reason} ->
          not_moving(reason)
          plan_first(routed -- short)
      end
    end
  end

  # Those of `routed` there are no addresses for now, and why.
  defp without_room(routed) do
    case routed |> Enum.map(&RouteNetwork.name/1) |> Network.without_room() do
      :none -> {[], nil}
      {names, reason} -> {Enum.filter(routed, &(RouteNetwork.name(&1) in names)), reason}
    end
  end

  defp not_moving(reason), do: Logger.debug("[route_move] not moving apps: #{reason}")

  defp plan_first(waiting) do
    Enum.reduce_while(waiting, :ok, fn deployment, :ok ->
      case Deployments.plan_route_move(deployment) do
        {:ok, release} ->
          Logger.info("[route_move] moving deployment ##{deployment.id} in release #{release.id}")
          {:halt, :ok}

        {:error, reason} ->
          Logger.warning(
            "[route_move] deployment ##{deployment.id} not moved yet: #{inspect(reason)}"
          )

          {:cont, :ok}
      end
    end)
  end

  @doc """
  Where the move stands: the apps in each `t:group/0`, with what the operator has to know or
  do as the `reason`, and what keeps the waiting ones waiting (`blocked`).
  """
  @spec status() :: {:ok, status()} | {:error, term()}
  def status do
    with {:ok, orchestrator} <- Homelab.Config.fetch_orchestrator(),
         {:ok, services} <- orchestrator.list_services(),
         {:ok, shared} <- Network.workloads_on(Infrastructure.internal_network()),
         moves = latest_moves(),
         movable = movable(shared, Map.keys(moves)),
         {:ok, links} <- CrossSpaceNames.links(Infrastructure.internal_network()) do
      workloads = Map.new(services, &{&1.id, &1})

      groups =
        movable
        |> Enum.map(fn deployment ->
          move = moves[deployment.id]
          links = links[deployment.id]

          group =
            deployment
            |> group(workloads, shared, move)
            |> last_deploy(deployment)
            |> held(links)

          {group,
           %{
             deployment: deployment,
             release: move,
             at: move && move.updated_at,
             reason: reason(group, deployment, move, links)
           }}
        end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      waiting = for entry <- Map.get(groups, :waiting, []), do: entry.deployment
      failed = for entry <- Map.get(groups, :failed, []), do: entry.release

      {:ok,
       @groups
       |> Map.new(&{&1, Map.get(groups, &1, [])})
       |> Map.put(:blocked, blocked(waiting, failed))}
    end
  end

  @doc """
  Lets every app whose move failed be moved again, starting now. What keeps the moves from
  going on is looked at anew, the host's routes among it.
  """
  @spec retry_failed() :: :ok | {:error, Ecto.Changeset.t()}
  def retry_failed do
    newest = moves() |> select([r], max(r.id)) |> Repo.one() || 0
    KnownRoutes.forget()

    with {:ok, _setting} <-
           Settings.set(@retried_setting, to_string(newest), category: "system"),
         do: Reconciler.request_sync()
  end

  # Every deployment a move can be for: those with a route, those on the shared network and
  # those with one of `ids`.
  defp movable(shared, ids) do
    (Deployments.list_route_carriers() ++
       Deployments.list_deployments_among(ids, MapSet.to_list(shared)))
    |> Enum.uniq_by(& &1.id)
    |> Enum.sort_by(& &1.id)
  end

  defp group(deployment, workloads, shared, move) do
    workload = workloads[deployment.external_id]
    place = place(deployment, workload, shared)

    cond do
      in_progress?(move) -> :moving
      place != :elsewhere and recently_moved?(move) -> :moved
      place == :own or Deployment.operator_stopped?(deployment) -> :nothing
      failed?(move) -> :failed
      place == :elsewhere -> unmoved(deployment.status, workload)
      true -> without_place(workload, move)
    end
  end

  # Putting the previous container back may be what failed.
  defp without_place(nil, %Release{status: status}) when status in @failed, do: :down
  defp without_place(_workload, _move), do: :nothing

  defp in_progress?(nil), do: false
  defp in_progress?(%Release{} = move), do: not Release.terminal?(move)

  # An app that is still where it was and that no move has tried, or that may be tried
  # again. Only a running one is moved without anybody doing anything.
  defp unmoved(:running, %{state: :restarting}), do: :starting
  defp unmoved(:running, _workload), do: :waiting
  defp unmoved(:stopped, _workload), do: :down
  defp unmoved(:failed, %{state: state}) when state in [:running, :restarting], do: :crashed
  defp unmoved(:failed, _workload), do: :down

  defp unmoved(status, %{health: :unhealthy}) when status in [:pending, :deploying],
    do: :unhealthy

  defp unmoved(status, _workload) when status in [:pending, :deploying], do: :starting
  defp unmoved(:removing, _workload), do: :nothing

  # What the newest release of an app says about one that is not up, or not on its network.
  defp last_deploy(group, _deployment) when group in [:moving, :moved, :waiting, :nothing],
    do: group

  defp last_deploy(group, deployment) do
    release = Releases.driving_release(deployment.id)

    cond do
      release == nil -> group
      not Release.terminal?(release) -> :deploying
      group == :crashed and release.status in @failed -> :deploy_failed
      true -> group
    end
  end

  defp held(:waiting, links) when links != nil, do: :held
  defp held(group, _links), do: group

  defp reason(:failed, deployment, move, links) do
    sentences([
      move.error_message,
      RouteMoveFailure.since(move, links),
      if(deployment.status in [:stopped, :failed], do: "It is not running now.")
    ])
  end

  defp reason(group, _deployment, _move, _links) when group in [:moving, :moved, :nothing],
    do: nil

  defp reason(:deploying, _deployment, _move, _links),
    do: "It is being deployed, and that moves it too."

  defp reason(:held, _deployment, move, links),
    do: sentences([RouteHold.held(links), last_failure(move)])

  # A Start moves these, held or not, so what it takes from them comes before it.
  defp reason(group, deployment, move, links) when group in [:down, :crashed, :deploy_failed] do
    sentences([
      not_up(group, deployment),
      if(links, do: RouteHold.start(links), else: to_start(group)),
      last_failure(move)
    ])
  end

  defp reason(group, _deployment, move, nil), do: sentences([soon(group), last_failure(move)])

  defp reason(group, _deployment, move, links),
    do: sentences([not_yet(group), RouteHold.held(links), last_failure(move)])

  # On Docker Engine the reconciler reports one whose container runs again as running once it
  # has stayed up, and a running one is moved.
  defp to_start(group) do
    if group == :down or Homelab.Config.orchestrator() == DockerSwarm,
      do: "Press Start on its page: that moves it too.",
      else:
        "It moves by itself once it has stayed up for a while. Press Start on its page to " <>
          "move it now."
  end

  defp not_up(:down, _deployment), do: "It is not running."
  defp not_up(:deploy_failed, _deployment), do: "Its last deploy failed."

  defp not_up(:crashed, %{error_message: error}) when error in [nil, ""],
    do: "It stopped after it was deployed."

  defp not_up(:crashed, %{error_message: error}),
    do: "It stopped after it was deployed (#{error})."

  defp not_yet(:unhealthy), do: "It is unhealthy."
  defp not_yet(:starting), do: "It is not up yet."

  defp soon(:unhealthy), do: "It is unhealthy. It moves by itself once it is healthy."
  defp soon(:starting), do: "It is not up yet. It moves by itself once it is."
  defp soon(:waiting), do: "It moves by itself when its turn comes."

  defp last_failure(%Release{status: status, error_message: error}) when status in @failed,
    do: "Its last move failed: #{error}"

  defp last_failure(_move), do: nil

  defp sentences(parts), do: parts |> Enum.reject(&is_nil/1) |> Enum.join(" ")

  # `:own`, on its route network, or on none for an app without a route; `:elsewhere`, on
  # another, or on the shared one; `:nowhere` for an app with no container, or one whose
  # route was added in its settings and is not on its container yet.
  defp place(deployment, workload, shared) do
    own = RouteNetwork.name(deployment)
    labelled = labelled_network(workload)

    cond do
      deployment.external_id in shared -> :elsewhere
      workload != nil and not SpecBuilder.carries_route?(deployment) -> :own
      labelled == nil -> :nowhere
      labelled == own -> :own
      true -> :elsewhere
    end
  end

  defp labelled_network(nil), do: nil
  defp labelled_network(%{labels: labels}), do: RouteNetwork.of_labels(labels)

  defp failed?(nil), do: false
  defp failed?(%Release{network_failure: "range"}), do: false
  defp failed?(%Release{} = move), do: move.status in @failed and move.id > retried_release()

  defp tried_just_now?(%Release{network_failure: "range", status: status} = move)
       when status in @failed,
       do:
         move.id > retried_release() and
           NaiveDateTime.diff(NaiveDateTime.utc_now(), move.updated_at) < @again_after_seconds

  defp tried_just_now?(_move), do: false

  defp retried_release, do: String.to_integer(Settings.get(@retried_setting, "0"))

  defp recently_moved?(%Release{status: :running, updated_at: at}),
    do: NaiveDateTime.diff(NaiveDateTime.utc_now(), at, :day) < @shown_for_days

  defp recently_moved?(_move), do: false

  # Why none of the `waiting` apps is moved, with the `failed` moves of others.
  defp blocked([], _failed), do: nil

  defp blocked(waiting, failed) do
    not_yet() || docker_without_addresses(failed) ||
      if(Enum.all?(waiting, &SpecBuilder.carries_route?/1),
        do: traefik_not_ready() || room_for_none(waiting)
      )
  end

  defp room_for_none(waiting) do
    case without_room(waiting) do
      {short, reason} when length(short) == length(waiting) -> reason
      _some_or_all_have -> nil
    end
  end

  # Why no app at all is moved, not even one that needs no addresses.
  defp not_yet do
    if GatewayProvisioner.settled?(),
      do: range_not_settled(),
      else: "HIAB has just started and looks after its Traefik first."
  end

  defp range_not_settled do
    case Network.settle_range() do
      :ok -> nil
      {:error, message} -> message
    end
  end

  defp docker_without_addresses(failed),
    do: Enum.find_value(failed, &(&1.network_failure == "docker" && &1.error_message))

  defp traefik_not_ready do
    with :ok <- access().ready(), :ok <- access().up_to_date() do
      nil
    else
      {:error, :due_for_replacement} ->
        "HIAB's Traefik (#{Infrastructure.traefik_container()}) has to be replaced first, " <>
          "and HIAB tries that every five minutes." <> last_try(GatewayProvisioner.last_result())

      {:error, :traefik_not_running} ->
        "HIAB's Traefik (#{Infrastructure.traefik_container()}) is not running."

      {:error, reason} ->
        "Traefik cannot be asked whether a route answers: #{inspect(reason)}"
    end
  end

  defp last_try({:error, reason}),
    do: " The last try failed: #{docker_message(reason) || inspect(reason)}"

  defp last_try(_not_tried_or_done), do: ""

  # What Docker says is the part of a failed create or start an operator can act on.
  defp docker_message(%{"message" => message}) when is_binary(message), do: message

  defp docker_message(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.find_value(&docker_message/1)

  defp docker_message(_reason), do: nil

  # The newest move of each deployment that had one.
  defp latest_moves do
    moves()
    |> distinct([r], r.deployment_id)
    |> order_by([r], asc: r.deployment_id, desc: r.id)
    |> select_merge([r], %{network_failure: subquery(network_failure())})
    |> Repo.all()
    |> Map.new(&{&1.deployment_id, &1})
  end

  # For each of the `moves/0`, by its name there.
  defp network_failure do
    from s in ReleaseStep,
      where: s.release_id == parent_as(:move).id,
      where: s.type == :ensure_route_network and s.status == :failed,
      where: not is_nil(fragment("?->>'failure'", s.resource_handle)),
      limit: 1,
      select: fragment("?->>'failure'", s.resource_handle)
  end

  defp moves do
    kind = Deployments.route_move_kind()
    from(r in Release, as: :move, where: fragment("?->>'kind'", r.plan) == ^kind)
  end

  defp access,
    do: Application.get_env(:homelab, :traefik_access, Homelab.Infrastructure.TraefikAccess)
end
