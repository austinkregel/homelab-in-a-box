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

  ## What it leaves alone

  An app that is not running, stopped by its operator or not. One that is in another
  release, or stopped for a backup. One whose last move failed: a move that fails puts the
  previous container back, still on the network it was on, and trying again by itself would
  restart the app on every pass. It stays on the list with its reason until
  `retry_failed/0`, or until any release of it succeeds.

  No app with a route is moved while Traefik cannot be asked whether it answers, and nothing
  more once Docker has no addresses left for another network, since every further move would
  fail the same way.

  ## Where its state is

  Which network an app is on is read from Docker: its workload's Traefik label, and what is
  on the shared network. What happened to a move is read from its release. There is nothing else to keep, so HIAB can stop at any
  moment: the release is resumed like any other, and the next pass reads the rest again.
  """

  import Ecto.Query

  require Logger

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Release, RouteNetwork}
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Docker.Network
  alias Homelab.Infrastructure
  alias Homelab.Repo
  alias Homelab.Services.Reconciler
  alias Homelab.Settings

  @failed [:rolled_back, :rollback_failed, :failed]

  # The newest move release there was when a retry was last asked for: a move that failed
  # up to then does not hold its app back any more.
  @retried_setting "route_move_retried_release"

  # How long a finished move stays on the list once there is nothing left to do.
  @shown_for_days 7

  @type entry :: %{
          deployment: Deployment.t(),
          release: Release.t() | nil,
          at: NaiveDateTime.t() | nil,
          reason: String.t() | nil
        }

  @type status :: %{
          waiting: [entry()],
          moving: [entry()],
          failed: [entry()],
          moved: [entry()],
          blocked: String.t() | nil
        }

  @doc """
  Plans the next move, unless one is in progress. `workloads` are the orchestrator's
  managed workloads by id, and `held` the ids of the deployments a release or a backup
  holds. An app whose move cannot be planned does not keep the others waiting.
  """
  @spec advance(%{String.t() => map()}, MapSet.t()) :: :ok
  def advance(workloads, held) do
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

    waiting =
      for deployment <- movable(shared, []),
          place(deployment, workloads, shared) == :elsewhere,
          deployment.status == :running,
          not MapSet.member?(held, deployment.id),
          not failed?(moves[deployment.id]),
          do: deployment

    cond do
      waiting == [] -> :ok
      Enum.any?(moves, fn {_id, move} -> not Release.terminal?(move) end) -> :ok
      # `status/0` shows the reason, for as long as it lasts.
      reason = out_of_addresses(moves) -> not_moving(reason)
      true -> waiting |> Enum.split_with(&SpecBuilder.carries_route?/1) |> plan_next()
    end
  end

  # An app without a route goes before the others: it may be the database of one of them,
  # which finds it again once both are off the shared network.
  defp plan_next({routed, []}) do
    if reason = traefik_not_ready(), do: not_moving(reason), else: plan_first(routed)
  end

  defp plan_next({_routed, unrouted}), do: plan_first(unrouted)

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
  Where the move stands: the apps waiting for theirs, the one in progress, those whose last
  move failed (`reason` says why) and those moved in the last #{@shown_for_days} days, and
  what keeps the waiting ones waiting (`blocked`).
  """
  @spec status() :: {:ok, status()} | {:error, term()}
  def status do
    with {:ok, orchestrator} <- Homelab.Config.fetch_orchestrator(),
         {:ok, services} <- orchestrator.list_services(),
         {:ok, shared} <- Network.workloads_on(Infrastructure.internal_network()) do
      workloads = Map.new(services, &{&1.id, &1})
      moves = latest_moves()

      groups =
        movable(shared, Map.keys(moves))
        |> Enum.map(&{group(&1, place(&1, workloads, shared), moves[&1.id]), &1})
        |> Enum.map(fn {group, deployment} ->
          {group, entry(deployment, moves[deployment.id])}
        end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      waiting = Map.get(groups, :waiting, [])

      {:ok,
       %{
         waiting: waiting,
         moving: Map.get(groups, :moving, []),
         failed: Map.get(groups, :failed, []),
         moved: Map.get(groups, :moved, []),
         blocked: blocked(waiting, moves)
       }}
    end
  end

  @doc "Lets every app whose move failed be moved again, starting now."
  @spec retry_failed() :: :ok | {:error, Ecto.Changeset.t()}
  def retry_failed do
    newest = moves() |> select([r], max(r.id)) |> Repo.one() || 0

    with {:ok, _setting} <-
           Settings.set(@retried_setting, to_string(newest), category: "system"),
         do: Reconciler.request_sync()
  end

  # A failed move is listed for as long as the app is not on its own network, whether or
  # not it still has a container: putting the previous one back may be what failed.
  # Every deployment a move can be for: those with a route, those on the shared network and
  # those with one of `ids`.
  defp movable(shared, ids) do
    (Deployments.list_route_carriers() ++
       Deployments.list_deployments_among(ids, MapSet.to_list(shared)))
    |> Enum.uniq_by(& &1.id)
    |> Enum.sort_by(& &1.id)
  end

  defp group(deployment, place, move) do
    cond do
      place != :elsewhere and recently_moved?(move) -> :moved
      place == :own -> :nothing
      true -> unmoved_group(deployment, place, move)
    end
  end

  defp unmoved_group(deployment, place, move) do
    cond do
      Deployment.operator_stopped?(deployment) -> :nothing
      move != nil and not Release.terminal?(move) -> :moving
      failed?(move) -> :failed
      place == :elsewhere -> :waiting
      true -> :nothing
    end
  end

  defp entry(deployment, move) do
    %{
      deployment: deployment,
      release: move,
      at: move && move.updated_at,
      reason: move && move.error_message
    }
  end

  # `:own`, on its route network; `:elsewhere`, on another, or on the shared one; `:nowhere`
  # without a workload whose labels name one. The last is an app with no container, one
  # without a route, or one whose route was added in its settings and is not on its
  # container yet.
  defp place(deployment, workloads, shared) do
    own = RouteNetwork.name(deployment)
    labelled = labelled_network(workloads[deployment.external_id])

    cond do
      deployment.external_id in shared -> :elsewhere
      labelled == nil -> :nowhere
      labelled == own -> :own
      true -> :elsewhere
    end
  end

  defp labelled_network(nil), do: nil
  defp labelled_network(%{labels: labels}), do: RouteNetwork.of_labels(labels)

  defp failed?(nil), do: false
  defp failed?(%Release{} = move), do: move.status in @failed and move.id > retried_release()

  defp retried_release, do: String.to_integer(Settings.get(@retried_setting, "0"))

  defp recently_moved?(%Release{status: :running, updated_at: at}),
    do: NaiveDateTime.diff(NaiveDateTime.utc_now(), at, :day) < @shown_for_days

  defp recently_moved?(_move), do: false

  # Why none of the `waiting` apps is moved.
  defp blocked([], _moves), do: nil

  defp blocked(waiting, moves) do
    out_of_addresses(moves) ||
      if(Enum.all?(waiting, &SpecBuilder.carries_route?(&1.deployment)), do: traefik_not_ready())
  end

  defp out_of_addresses(moves) do
    Enum.find_value(moves, fn {_id, move} ->
      if failed?(move) and (move.error_message || "") =~ Network.address_pools_doc(),
        do: move.error_message
    end)
  end

  defp traefik_not_ready do
    case access().ready() do
      :ok ->
        nil

      {:error, :traefik_not_running} ->
        "HIAB's Traefik (#{Homelab.Infrastructure.traefik_container()}) is not running."

      {:error, reason} ->
        "Traefik cannot be asked whether a route answers: #{inspect(reason)}"
    end
  end

  # The newest move of each deployment that had one.
  defp latest_moves do
    moves()
    |> distinct([r], r.deployment_id)
    |> order_by([r], asc: r.deployment_id, desc: r.id)
    |> Repo.all()
    |> Map.new(&{&1.deployment_id, &1})
  end

  defp moves do
    kind = Deployments.route_move_kind()
    from(r in Release, where: fragment("?->>'kind'", r.plan) == ^kind)
  end

  defp access,
    do: Application.get_env(:homelab, :traefik_access, Homelab.Infrastructure.TraefikAccess)
end
