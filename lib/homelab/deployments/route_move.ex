defmodule Homelab.Deployments.RouteMove do
  @moduledoc """
  Moves running apps onto their route networks (`Homelab.Deployments.RouteNetwork`).

  An app deployed before route networks existed shares a network with HIAB and with every
  other routed app until it is deployed again. The reconciler calls `advance/2` on every
  pass, starting with the one HIAB makes at boot, and it plans one release at a time
  (`Deployments.plan_route_move/1`) until none is left. Any other release of such an app
  moves it too, because every release builds the container for its route network.

  ## What it leaves alone

  An app that is not running, stopped by its operator or not. One that is in another
  release, or stopped for a backup. One whose last move failed: a move that fails puts the
  previous container back, still on the network it was on, and trying again by itself would
  restart the app on every pass. It stays on the list with its reason until
  `retry_failed/0`, or until any release of it succeeds.

  Nothing is moved while Traefik cannot be asked whether a route answers, and nothing more
  once Docker has no addresses left for another network, since every further move would
  fail the same way.

  ## Where its state is

  Which network an app is on is read from its workload's Traefik label, and what happened
  to a move from its release. There is nothing else to keep, so HIAB can stop at any
  moment: the release is resumed like any other, and the next pass reads the rest again.
  """

  import Ecto.Query

  require Logger

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Release, RouteNetwork}
  alias Homelab.Docker.Network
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
    moves = latest_moves()

    waiting =
      for deployment <- Deployments.list_route_carriers(),
          place(deployment, workloads) == :elsewhere,
          deployment.status == :running,
          not MapSet.member?(held, deployment.id),
          not failed?(moves[deployment.id]),
          do: deployment

    cond do
      waiting == [] -> :ok
      Enum.any?(moves, fn {_id, move} -> not Release.terminal?(move) end) -> :ok
      # `status/0` shows the reason, for as long as it lasts.
      reason = blocked(moves) -> Logger.debug("[route_move] not moving apps: #{reason}")
      true -> plan_first(waiting)
    end
  end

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
         {:ok, services} <- orchestrator.list_services() do
      workloads = Map.new(services, &{&1.id, &1})
      moves = latest_moves()

      groups =
        Deployments.list_route_carriers()
        |> Enum.map(&{group(&1, workloads, moves[&1.id]), entry(&1, moves[&1.id])})
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      waiting = Map.get(groups, :waiting, [])

      {:ok,
       %{
         waiting: waiting,
         moving: Map.get(groups, :moving, []),
         failed: Map.get(groups, :failed, []),
         moved: Map.get(groups, :moved, []),
         blocked: if(waiting == [], do: nil, else: blocked(moves))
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
  defp group(deployment, workloads, move) do
    case place(deployment, workloads) do
      :own -> if recently_moved?(move), do: :moved, else: :nothing
      place -> unmoved_group(deployment, place, move)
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

  # `:own`, on its route network; `:elsewhere`, on another; `:nowhere` without a workload
  # whose labels name one. The last is an app with no container, or one whose route was
  # added in its settings and is not on its container yet.
  defp place(deployment, workloads) do
    own = RouteNetwork.name(deployment)

    with %{labels: labels} <- workloads[deployment.external_id],
         network when is_binary(network) <- RouteNetwork.of_labels(labels) do
      if network == own, do: :own, else: :elsewhere
    else
      _ -> :nowhere
    end
  end

  defp failed?(nil), do: false
  defp failed?(%Release{} = move), do: move.status in @failed and move.id > retried_release()

  defp retried_release, do: String.to_integer(Settings.get(@retried_setting, "0"))

  defp recently_moved?(%Release{status: :running, updated_at: at}),
    do: NaiveDateTime.diff(NaiveDateTime.utc_now(), at, :day) < @shown_for_days

  defp recently_moved?(_move), do: false

  defp blocked(moves) do
    out_of_addresses =
      Enum.find_value(moves, fn {_id, move} ->
        if failed?(move) and (move.error_message || "") =~ Network.address_pools_doc(),
          do: move.error_message
      end)

    out_of_addresses || traefik_not_ready()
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
