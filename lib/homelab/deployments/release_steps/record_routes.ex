defmodule Homelab.Deployments.ReleaseSteps.RecordRoutes do
  @moduledoc """
  Records, just before a move onto a route network stops anything, which of the routes it
  is about to move get an answer and which of the containers are up.

  That is what the rest of the release holds the new containers to. A route that answered
  has to answer again, and as well as it did (`VerifyRoute`), and a container that was up
  has to come up again (`DeployContainer`, `AwaitHealth`). Nothing is asked of one that did
  not work before: its move cannot make it worse, and waiting for it would keep it, and
  every app that shares its namespace, on the network they have to leave.

  An app that is only slow for a moment should not lose that protection, so it keeps asking
  until everything works or `route_record_within_ms` has passed, and the last answer it got
  in that time counts. A server error is asked about again too: an app that has just started
  may give one before it works. The app runs meanwhile.

  What did not work is written on the step as a note.

  The step's handle holds `"up"`, the ids of the deployments that were up, and `"routes"`,
  each route with whether it `"answered"` and with which `"status"`.

  No `compensate/2`: asking creates nothing to undo.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Config
  alias Homelab.Deployments
  alias Homelab.Deployments.{Releases, RouteProbe}
  alias Homelab.Deployments.ReleaseSteps.AwaitHealth

  @not_up "It was not up before the move, so the move does not wait for it."

  @impl true
  def run(step, ctx) do
    members =
      for id <- step.resource_handle["deployment_ids"],
          do: id |> Deployments.get_deployment!() |> Deployments.with_associations()

    carrier = Enum.find(members, &(&1.id == step.resource_handle["deployment_id"]))
    routes = RouteProbe.routes(carrier)
    deadline = System.monotonic_time(:millisecond) + within_ms()

    seen = poll(%{members: members, routes: routes}, %{up: [], answers: %{}}, deadline)

    if note = note(members, routes, seen),
      do: Releases.record_step_note(step, note, lease: ctx[:lease_owner])

    {:ok,
     Map.merge(step.resource_handle, %{
       "up" => Enum.map(seen.up, & &1.id),
       "routes" => Enum.map(routes, &RouteProbe.dump(&1, Map.get(seen.answers, &1, :none)))
     })}
  end

  defp poll(all, seen, deadline) do
    seen = %{
      up: seen.up ++ Enum.filter(all.members -- seen.up, &up?/1),
      answers:
        for(
          route <- Enum.reject(all.routes, &works?(seen.answers[&1])),
          {:ok, _status} = answer <- [RouteProbe.answer(route)],
          into: seen.answers,
          do: {route, answer}
        )
    }

    all_work? = all.members -- seen.up == [] and Enum.all?(all.routes, &works?(seen.answers[&1]))

    if all_work? or System.monotonic_time(:millisecond) >= deadline do
      seen
    else
      Process.sleep(interval_ms())
      poll(all, seen, deadline)
    end
  end

  defp works?({:ok, status}), do: status not in 500..599
  defp works?(nil), do: false

  # Running for a while, since one that keeps crashing runs for a moment after every
  # restart, and not unhealthy by a healthcheck of its own or of its image.
  defp up?(%{external_id: nil}), do: false

  defp up?(deployment) do
    case Config.orchestrator().get_service(deployment.external_id) do
      {:ok, %{health: health}} when health in [:starting, :unhealthy] -> false
      {:ok, service} -> AwaitHealth.up?(service, nil, DateTime.utc_now()) == :ready
      _ -> false
    end
  end

  defp note(members, routes, seen) do
    down = members -- seen.up
    silent = (routes -- Map.keys(seen.answers)) |> Enum.map(& &1.host) |> Enum.uniq()

    [
      if(down != [],
        do: "Not up before the move: #{Enum.map_join(down, ", ", & &1.app_template.name)}."
      ),
      if(silent != [], do: "No answer before the move: #{Enum.join(silent, ", ")}.")
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      found -> Enum.join(found ++ ["The move does not wait for that."], " ")
    end
  end

  @doc """
  What this step recorded in `release`: `{:ok, handle}`, or `:none` for a release that does
  not take it.
  """
  @spec recorded(map() | nil) :: {:ok, map()} | :none
  def recorded(nil), do: :none

  def recorded(release) do
    release.id
    |> Releases.get_release()
    |> Map.fetch!(:steps)
    |> Enum.find(&(&1.type == :record_routes and &1.status == :completed))
    |> case do
      %{resource_handle: handle} -> {:ok, handle}
      nil -> :none
    end
  end

  @doc """
  Whether `release` has to see `deployment_id` up before it goes on: `:run`, unless this
  step recorded that it was not up before, then `{:skip, why}`.
  """
  @spec wait_for(map() | nil, term()) :: :run | {:skip, String.t()}
  def wait_for(release, deployment_id) do
    case recorded(release) do
      {:ok, %{"up" => up}} -> if deployment_id in up, do: :run, else: {:skip, @not_up}
      :none -> :run
    end
  end

  defp within_ms, do: Application.get_env(:homelab, :route_record_within_ms, 15_000)
  defp interval_ms, do: Application.get_env(:homelab, :verify_route_interval_ms, 1_000)
end
