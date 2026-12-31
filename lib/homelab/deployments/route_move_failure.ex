defmodule Homelab.Deployments.RouteMoveFailure do
  @moduledoc """
  What to tell the operator about a move onto a route network that failed
  (`Homelab.Deployments.RouteMove`), once it is rolled back.

  The rollback starts the previous containers again and knows nothing of what happens to
  them after that. One that needs an app in another space to start exits again when that app
  has moved and no longer answers to its name. So the containers are watched here until they
  have been up for as long as a deploy asks for, or are down, and the text says which.
  """

  import Ecto.Query

  alias Homelab.Config
  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Release}
  alias Homelab.Deployments.ReleaseSteps.AwaitHealth
  alias Homelab.Repo

  @typedoc "`reason` is kept on the release, and `notice` is the text of the notification."
  @type text :: %{title: String.t(), reason: String.t(), notice: String.t()}

  @doc """
  The text for `release`, a move that failed with `why` and whose rollback has run. Waits
  while a container that was put back is not known to be up or down.
  """
  @spec describe(Release.t(), String.t()) :: text()
  def describe(release, why) do
    put_back = put_back(release)
    fates = fates(put_back, System.monotonic_time(:millisecond) + within_ms())
    down = for {deployment, :down} <- fates, do: deployment

    cond do
      down != [] ->
        down(release, down, why)

      put_back == [] ->
        text(release, why, "")

      Enum.all?(fates, &match?({_deployment, :up}, &1)) ->
        text(release, why, " Its previous container runs again.")

      true ->
        unknown(release, why)
    end
  end

  @doc "The text when the containers could not be watched."
  @spec unknown(Release.t(), String.t()) :: text()
  def unknown(release, why),
    do: text(release, why, " HIAB could not find out whether its previous container runs.")

  defp text(release, why, state) do
    label = label(Deployments.get_deployment!(release.deployment_id))
    notice = "#{label} was not moved to a network of its own.#{state} The reason: #{why}"
    %{title: title(label), reason: why, notice: notice}
  end

  defp title(label), do: "Moving #{label} failed"

  defp down(release, down, why) do
    names = down |> Enum.map(&label/1) |> join()
    {is, it, its} = if match?([_], down), do: {"is", "it", "its"}, else: {"are", "them", "their"}

    text =
      "#{names} #{is} down now. The move to a network of its own failed, and #{its} previous " <>
        "container did not stay up when HIAB put it back. #{advice(moved_before(release), it)} " <>
        "The move failed with: #{why}"

    label = label(Deployments.get_deployment!(release.deployment_id))
    %{title: title(label), reason: text, notice: text}
  end

  defp advice([], it), do: "Look in the log for the cause, then start #{it}."

  defp advice(moved, it) do
    "It may need an app in another space, which it can no longer reach by name once that app " <>
      "has moved. These have moved: #{join(Enum.map(moved, &in_space/1))}. If it needs one of " <>
      "them, use that app's public address in its settings, or put both in one space. Then " <>
      "start #{it}."
  end

  defp label(%{app_template: %{name: name}}), do: name

  @doc "An app and the space it is in, as a text names it."
  @spec in_space(Deployment.t()) :: String.t()
  def in_space(%{app_template: %{name: app}, tenant: %{name: space}}), do: "#{app} in #{space}"

  @doc "The items as a sentence lists them."
  @spec join([String.t()]) :: String.t()
  def join([one]), do: one

  def join(items) do
    {last, others} = List.pop_at(items, -1)
    "#{Enum.join(others, ", ")} and #{last}"
  end

  # The apps of other spaces that a move took off the shared network before this one.
  defp moved_before(release) do
    kind = Deployments.route_move_kind()

    Repo.all(
      from d in Deployment,
        join: r in Release,
        on: r.deployment_id == d.id,
        where: fragment("?->>'kind'", r.plan) == ^kind and r.status == :running,
        where: r.id < ^release.id and d.tenant_id != ^release.tenant_id,
        distinct: d.id,
        order_by: d.id,
        preload: [:tenant, :app_template]
    )
  end

  # The deployments whose previous container was up before the move and is theirs again. A
  # move that failed before it set anything aside has none, and neither has one that was
  # abandoned once the previous container was gone.
  defp put_back(release) do
    up = recorded(release, :record_routes, "up")

    for %{"deployment_id" => id, "id" => container} <-
          recorded(release, :set_aside_stack, "set_aside"),
        id in up,
        {:ok, %{external_id: ^container} = deployment} <- [Deployments.get_deployment(id)],
        do: Deployments.with_associations(deployment)
  end

  # What a step wrote down, whatever the rollback has made of the step since.
  defp recorded(release, type, key) do
    case Enum.find(release.steps, &(&1.type == type)) do
      %{resource_handle: %{^key => recorded}} -> recorded
      _not_reached -> []
    end
  end

  defp fates(put_back, deadline), do: Enum.map(put_back, &{&1, fate(&1, nil, deadline)})

  defp fate(deployment, seen, deadline) do
    case look(deployment, seen) do
      {:waiting, last, seen} ->
        if System.monotonic_time(:millisecond) >= deadline do
          last
        else
          Process.sleep(interval_ms())
          fate(deployment, seen, deadline)
        end

      settled ->
        settled
    end
  end

  # A container that Docker is about to start again is neither up nor down yet. One that
  # keeps being started is down when the time is over.
  defp look(deployment, seen) do
    case Config.orchestrator().get_service(deployment.external_id) do
      {:ok, %{state: state}} when state in [:stopped, :failed] ->
        :down

      {:ok, service} ->
        case AwaitHealth.up?(service, seen, DateTime.utc_now()) do
          :ready -> :up
          {:waiting, seen} -> {:waiting, :down, seen}
          _started_again -> {:waiting, :down, nil}
        end

      {:error, :not_found} ->
        :down

      {:error, _reason} ->
        {:waiting, :unknown, seen}
    end
  end

  # Room for a few starts, each of which has to last `AwaitHealth.stable_ms/0`.
  defp within_ms, do: 3 * AwaitHealth.stable_ms()
  defp interval_ms, do: Application.get_env(:homelab, :await_health_interval_ms, 3_000)
end
