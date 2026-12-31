defmodule Homelab.Backups.Hold do
  @moduledoc """
  The claim a backup or a restore has on an app while it needs the app stopped.

  Everything else in HIAB reads a stopped container as something to act on: the event
  listener marks the app failed, the reconciler cuts its route, a release replaces its
  container. A hold is the row that says the app is down on purpose. While it is active:

    * `Homelab.Services.Reconciler` and `Homelab.Services.DockerEventListener` leave the
      app as it is (`held_ids/0`, `covers?/2`);
    * no release runs for it (`unless_held/2`), and no hold is given while one is under way;
    * it cannot be stopped, restarted or removed (`held?/1`).

  It is also the record of what to put back. Everything that has to be undone is written
  to the row before it is done, so a HIAB that dies part way through finds the row when
  it starts again and gives the app back (`Homelab.Backups.recover_holds/1`).

  ## Network groups

  Containers that share another container's network lose it the moment that container
  stops, and keep a dead one when it comes back (`Homelab.Deployments.Netns`). So holding
  the container that owns a network holds everything living in it: those are stopped first
  and started last.
  """

  use Ecto.Schema
  import Ecto.Query

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Netns, Releases}
  alias Homelab.Docker.HelperContainer
  alias Homelab.Repo
  alias Homelab.Services.{DockerEventListener, Reconciler}

  require Logger

  schema "backup_holds" do
    field :kind, Ecto.Enum, values: [:backup, :restore]
    field :deployment_ids, {:array, :integer}

    # What was found running, in the order it is started again: each with its
    # `deployment_id` and the orchestrator's `pause_record`.
    field :workloads, {:array, :map}, default: []
    field :helpers, {:array, :string}, default: []

    # What a restore has to undo. `Homelab.Backups.Restore` writes and reads it.
    field :restore, :map
    field :released_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  # Every transaction that decides who has an app takes this lock, so none can miss
  # another being made.
  @lock 4_829_110_307

  # How long a finished hold is kept to tell late container events from new ones.
  @kept_for_seconds 24 * 60 * 60

  # -- taking one --

  @doc """
  Holds `deployment`, and everything in its network. Nothing is stopped yet.

  `{:error, {:busy, :backup}}` or `{:error, {:busy, :release}}` when something else has
  any of them: the caller can try again later.
  """
  @spec acquire(Deployment.t(), :backup | :restore) :: {:ok, t()} | {:error, term()}
  def acquire(%Deployment{} = deployment, kind) do
    members = members(deployment)
    ids = Enum.map(members, & &1.id)

    locked(fn ->
      cond do
        Enum.any?(ids, &held?/1) ->
          {:error, {:busy, :backup}}

        Enum.any?(ids, &(Releases.active_release_driving(&1) != nil)) ->
          {:error, {:busy, :release}}

        true ->
          forget_old()
          {:ok, Repo.insert!(%__MODULE__{kind: kind, deployment_ids: ids})}
      end
    end)
  end

  defp members(%Deployment{id: id}) do
    deployment = Deployments.get_deployment!(id)
    [deployment | Netns.children(deployment)]
  end

  defp forget_old do
    cutoff = DateTime.add(DateTime.utc_now(), -@kept_for_seconds, :second)
    Repo.delete_all(from h in __MODULE__, where: h.released_at < ^cutoff)
  end

  @doc """
  Runs `fun` unless one of `deployment_ids` is held, and returns `:held` when one is. No
  hold can be taken on any of them while `fun` runs.
  """
  @spec unless_held([integer()], (-> result)) :: result | :held when result: term()
  def unless_held(deployment_ids, fun) do
    locked(fn -> if Enum.any?(deployment_ids, &held?/1), do: :held, else: fun.() end)
  end

  @doc """
  Runs `fun` while nothing else decides who has an app: a hold, a release's lease, a move
  (`Deployments.plan_route_move/1`) or an operator's action (`Deployments.OperatorAction`).
  """
  @spec locked((-> result)) :: result | {:error, :rollback} when result: term()
  def locked(fun) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock($1)", [@lock])
      fun.()
    end)
    |> case do
      {:ok, result} -> result
      {:error, :rollback} = rolled_back -> rolled_back
    end
  end

  # -- asking --

  def active, do: Repo.all(from h in __MODULE__, where: is_nil(h.released_at), order_by: h.id)

  @doc "Every deployment an active hold has."
  def held_ids, do: active() |> Enum.flat_map(& &1.deployment_ids) |> MapSet.new()

  def held?(deployment_id) do
    Repo.exists?(
      from h in __MODULE__, where: is_nil(h.released_at) and ^deployment_id in h.deployment_ids
    )
  end

  @doc """
  Whether something that happened to a deployment's container at `at` happened while it
  was held. The daemon's events arrive after the fact, so the stop a backup made can be
  read once its hold is over.
  """
  def covers?(deployment_id, %DateTime{} = at) do
    Repo.exists?(
      from h in __MODULE__,
        where:
          ^deployment_id in h.deployment_ids and h.inserted_at <= ^at and
            (is_nil(h.released_at) or h.released_at >= ^at)
    )
  end

  # -- stopping and starting --

  @doc "Records a helper container, so that it is removed with the hold."
  def track_helper(%__MODULE__{id: id}, helper) do
    {1, _} =
      Repo.update_all(from(h in __MODULE__, where: h.id == ^id), push: [helpers: helper])

    :ok
  end

  def put_restore(%__MODULE__{id: id}, restore) do
    {1, _} = Repo.update_all(from(h in __MODULE__, where: h.id == ^id), set: [restore: restore])
    :ok
  end

  @doc """
  Whether everything the hold has can be stopped. An app on another node of a swarm
  cannot, and its volumes are not on this host either, so nothing may be mounted from here
  before this has passed.
  """
  @spec check_pausable(t()) :: :ok | {:error, term()}
  def check_pausable(%__MODULE__{} = hold) do
    with {:ok, _workloads} <- read_workloads(hold), do: :ok
  end

  @doc """
  Stops everything the hold has, having first recorded what was running. The deployments
  are read again here: a release may have replaced a container between the caller reading
  its deployment and the hold being taken.
  """
  @spec pause(t()) :: {:ok, t()} | {:error, term()}
  def pause(%__MODULE__{} = hold) do
    with {:ok, workloads} <- read_workloads(hold) do
      hold = hold |> Ecto.Changeset.change(workloads: workloads) |> Repo.update!()
      with :ok <- pause_all(Enum.reverse(workloads)), do: {:ok, hold}
    end
  end

  defp pause_all([]), do: :ok

  defp pause_all([%{"record" => record} | rest]),
    do: with(:ok <- orchestrator().pause(record), do: pause_all(rest))

  defp read_workloads(%__MODULE__{deployment_ids: ids}) do
    ids
    |> Enum.map(&Deployments.get_deployment!/1)
    |> Enum.filter(&is_binary(&1.external_id))
    |> Enum.reduce_while({:ok, []}, fn deployment, {:ok, workloads} ->
      case orchestrator().pause_record(deployment.external_id) do
        {:ok, record} ->
          workload = %{"deployment_id" => deployment.id, "record" => record}
          {:cont, {:ok, [workload | workloads]}}

        {:error, :not_found} ->
          {:cont, {:ok, workloads}}

        {:error, reason} ->
          {:halt, {:error, {:cannot_pause, reason}}}
      end
    end)
    |> case do
      {:ok, workloads} -> {:ok, Enum.reverse(workloads)}
      error -> error
    end
  end

  @doc """
  Starts what the hold stopped, removes its helpers and ends it.

  An app that was running is `:deploying` again until it is seen to be ready, as after any
  other start. One that will not start is marked failed and returned, and the hold ends
  all the same: the operator needs the app back in their hands to fix it.

  `{:error, reason}` when the daemon cannot be reached. The hold then stands, to be ended
  once it can.
  """
  @spec release(t()) :: {:ok, [{Deployment.t(), term()}]} | {:error, term()}
  def release(%__MODULE__{id: id}) do
    hold = Repo.get!(__MODULE__, id)

    with {:ok, failed} <- resume_all(hold.workloads) do
      Enum.each(hold.helpers, &remove_helper/1)

      hold
      |> Ecto.Changeset.change(released_at: DateTime.utc_now())
      |> Repo.update!()

      Reconciler.request_sync()
      {:ok, failed}
    end
  end

  defp resume_all(workloads) do
    Enum.reduce_while(workloads, {:ok, []}, fn workload, {:ok, failed} ->
      case resume(workload) do
        :ok -> {:cont, {:ok, failed}}
        {:failed, deployment, reason} -> {:cont, {:ok, [{deployment, reason} | failed]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp resume(%{"deployment_id" => id, "record" => record}) do
    case orchestrator().resume(record) do
      :ok ->
        if was_running?(record), do: starting_again(id)
        :ok

      # Gone while it was held, by someone else's hand. The reconciler reports that.
      {:error, :not_found} ->
        :ok

      {:error, {:connection_error, _} = reason} ->
        {:error, reason}

      {:error, reason} ->
        {:failed, not_started(id, reason), reason}
    end
  end

  defp was_running?(%{"running" => running}), do: running
  defp was_running?(%{"replicas" => replicas}), do: replicas > 0

  defp starting_again(id) do
    with {:ok, deployment} <- Deployments.get_deployment(id),
         {:ok, _deployment} <- Deployments.transition_status(deployment, :deploying, [:running]) do
      broadcast_status(id, :deploying)
    end
  end

  defp not_started(id, reason) do
    deployment = Deployments.get_deployment!(id)

    {_applied, deployment} =
      Deployments.transition_status(deployment, :failed, [:running, :deploying, :pending],
        error: "It was stopped for a backup and could not be started again: #{inspect(reason)}"
      )

    broadcast_status(id, :failed)
    deployment
  end

  defp broadcast_status(id, status) do
    Phoenix.PubSub.broadcast(
      Homelab.PubSub,
      DockerEventListener.topic(),
      {:deployment_status, id, status}
    )
  end

  # A helper left behind holds nothing but disk space, so it does not keep the app held.
  defp remove_helper(helper) do
    case HelperContainer.remove(helper) do
      :ok -> :ok
      {:error, reason} -> Logger.error("[backups] helper not removed: #{inspect(reason)}")
    end
  end

  defp orchestrator, do: Homelab.Config.orchestrator()
end
