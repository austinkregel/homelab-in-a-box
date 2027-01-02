defmodule Homelab.Deployments.RouteMoveFailure do
  @moduledoc """
  What to tell the operator about a move onto a route network that failed
  (`Homelab.Deployments.RouteMove`), once it is rolled back.

  The rollback starts the previous containers again and knows nothing of what happens to
  them after that. One that needs an app in another space to start exits again when that app
  has moved and no longer answers to its name. So the containers are watched here until they
  have been up for as long as a deploy asks for, or are down, and the text says which.

  An app that names one of another space where HIAB can read it is not moved
  (`Homelab.Deployments.CrossSpaceNames`). One that has the name in a file in a volume is,
  and all there is to see of that is a move that failed. So the text says that this may be
  the cause. It names another app only when the app's settings do, which they can when they
  were changed since: any other app that has moved is no more likely to be the cause.
  """

  import Ecto.Query

  require Logger

  alias Homelab.Config
  alias Homelab.Deployments
  alias Homelab.Deployments.{CrossSpaceNames, Deployment, Netns, Release, RouteHold}
  alias Homelab.Deployments.ReleaseSteps.AwaitHealth
  alias Homelab.Docker.Network
  alias Homelab.Infrastructure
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
        text(
          release,
          tried(release, why),
          " Its previous container was started again, and was up when HIAB stopped watching it."
        )

      true ->
        unknown(release, why)
    end
  end

  @doc "The text when the containers could not be watched."
  @spec unknown(Release.t(), String.t()) :: text()
  def unknown(release, why) do
    text(
      release,
      tried(release, why),
      " HIAB could not find out whether its previous container runs."
    )
  end

  defp text(release, why, state) do
    label = label(Deployments.get_deployment!(release.deployment_id))
    notice = "#{label} was not moved to a network of its own.#{state} The reason: #{why}"
    %{title: title(label), reason: why, notice: notice}
  end

  # A new container was made for the app and did not work.
  defp tried(release, why) do
    if other_spaces?(release),
      do:
        "#{why} If it needs an app in another space, by a name in a file that HIAB does not " <>
          "see, use the public address of that app there first.",
      else: why
  end

  # The settings of the app this release is of, and of those that run behind it.
  defp named(deployment_id) do
    case CrossSpaceNames.links(Infrastructure.internal_network(), [deployment_id]) do
      {:ok, links} ->
        named_apps(links[deployment_id])

      {:error, reason} ->
        Logger.warning(
          "[route_move] whether deployment ##{deployment_id} names an app of another space " <>
            "is not known: #{inspect(reason)}"
        )

        []
    end
  end

  defp named_apps(nil), do: []
  defp named_apps(%{names: names}), do: names |> Enum.map(& &1.app.id) |> Enum.uniq()

  defp other_spaces?(release),
    do: Repo.exists?(from d in Deployment, where: d.tenant_id != ^release.tenant_id)

  defp title(label), do: "Moving #{label} failed"

  defp down(release, down, why) do
    names = down |> Enum.map(&label/1) |> RouteHold.join()
    {is, it, its} = if match?([_], down), do: {"is", "it", "its"}, else: {"are", "them", "their"}

    text =
      "#{names} #{is} down now. The move to a network of its own failed, and #{its} previous " <>
        "container did not stay up when HIAB put it back. " <>
        "#{advice(release, moved_before(release), it)} The move failed " <>
        "with: #{why}"

    label = label(Deployments.get_deployment!(release.deployment_id))
    %{title: title(label), reason: text, notice: text}
  end

  @in_a_file "An app in another space can no longer be reached by name once it has moved: if a " <>
               "file that HIAB does not see has such a name in it, use the public address of " <>
               "that app there."

  defp advice(release, [], it) do
    if other_spaces?(release),
      do: "Look in the log for the cause. #{@in_a_file} Then start #{it}.",
      else: "Look in the log for the cause, then start #{it}."
  end

  defp advice(_release, moved, it), do: "#{no_longer_named(moved)} Then start #{it}."

  defp no_longer_named(moved) do
    "#{named_and_moved(moved)} The name does not work any more: use the public address of " <>
      "that app in its place."
  end

  defp moved_before(release), do: moved(release, :before, named(release.deployment_id))

  @doc """
  What may keep the container of `deployment` from staying up, when it is still on the
  network the apps shared and apps of other spaces are off it: the app reached them by name
  there. A container that was up when they moved can need the name only once it is started
  again. `nil` for an app on a network of its own, where no such name ever worked.
  """
  @spec crashed(Deployment.t()) :: String.t() | nil
  def crashed(deployment) do
    container = (Netns.donor(deployment) || deployment).external_id

    with [_ | _] = others <- routed_elsewhere(deployment),
         {:ok, shared} <- Network.workloads_on(Infrastructure.internal_network()),
         true <- container in shared,
         [_ | _] = moved <- Enum.reject(others, &(&1.external_id in shared)) do
      named = named(deployment.id)

      case Enum.filter(moved, &(&1.id in named)) do
        [] -> @in_a_file
        named -> no_longer_named(named)
      end
    else
      {:error, reason} ->
        Logger.warning(
          "[route_move] what deployment ##{deployment.id} shares a network with is not " <>
            "known: #{inspect(reason)}"
        )

        nil

      _nothing_moved ->
        nil
    end
  end

  defp routed_elsewhere(%{tenant_id: space}) do
    for app <- Deployments.list_route_carriers(),
        app.tenant_id != space and app.external_id != nil,
        do: app
  end

  @doc """
  What has changed for the app since its move, `release`, failed: the apps of other spaces
  that its settings name, by its `links`, and that moved after it. `nil` when there are
  none, or when the move failed before it had started the app anew.
  """
  @spec since(Release.t(), CrossSpaceNames.links() | nil) :: String.t() | nil
  def since(release, links) do
    release = Repo.preload(release, :steps)

    with [_ | _] <- recorded(release, :set_aside_stack, "set_aside"),
         [_ | _] = moved <- moved(release, :after, named_apps(links)) do
      "#{named_and_moved(moved)} It may not come up again once it is stopped or moved, until " <>
        "it uses the public address of that app. Change that before you press Move again."
    else
      [] -> nil
    end
  end

  defp named_and_moved([one]),
    do: "An app that its settings name has moved: #{RouteHold.in_space(one)}."

  defp named_and_moved(several),
    do: "Apps that its settings name have moved: #{list(several)}."

  defp list(apps), do: apps |> Enum.map(&RouteHold.in_space/1) |> RouteHold.join()

  defp label(%{app_template: %{name: name}}), do: name

  # Those of the apps with `ids` that a move took off the shared network before or after this
  # one.
  defp moved(_release, _side, []), do: []

  defp moved(release, side, ids) do
    kind = Deployments.route_move_kind()

    side =
      case side do
        :before -> dynamic([d, r], r.id < ^release.id)
        :after -> dynamic([d, r], r.id > ^release.id)
      end

    Repo.all(
      from d in Deployment,
        join: r in Release,
        on: r.deployment_id == d.id,
        where: fragment("?->>'kind'", r.plan) == ^kind and r.status == :running,
        where: d.id in ^ids,
        where: ^side,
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
