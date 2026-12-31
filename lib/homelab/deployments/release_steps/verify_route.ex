defmodule Homelab.Deployments.ReleaseSteps.VerifyRoute do
  @moduledoc """
  Waits until Traefik gets an answer from the release's deployment over its route network
  (`Homelab.Deployments.RouteProbe`) on every route that got one before
  (`ReleaseSteps.RecordRoutes`), and fails the release when it does not.

  Planned by a move onto a route network, before the previous container is removed, so a
  route that does not come up brings that container back. That is also why it is not
  `VerifyPublicUrl`: whether the public URL answers depends on DNS and on certificates,
  which are no reason to undo a move, while this asks Traefik directly.

  It waits for the step's `"timeout_ms"`: an app can take minutes to start listening, and
  Traefik's Swarm provider looks for changes only every 15 seconds.

  No `compensate/2`: asking creates nothing to undo.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Deployments
  alias Homelab.Deployments.ReleaseSteps.{Conditions, RecordRoutes}
  alias Homelab.Deployments.RouteProbe

  @impl true
  def skip?(_step, ctx) do
    Conditions.all(ctx.facts, [{:carries_route?, "Traefik routes nothing to its container"}])
  end

  @impl true
  def run(step, ctx) do
    %{"deployment_id" => id, "timeout_ms" => timeout_ms} = step.resource_handle
    {:ok, before} = RecordRoutes.recorded(ctx.release)
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll(Deployments.get_deployment!(id), before, deadline)
  end

  # The reason reported is the last one: what is wrong by the end is what is worth acting on.
  defp poll(deployment, before, deadline) do
    case RouteProbe.check(deployment, before) do
      {:ok, hosts} ->
        {:ok, %{"deployment_id" => deployment.id, "hosts" => hosts}}

      {:error, message} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, message}
        else
          Process.sleep(interval_ms())
          poll(deployment, before, deadline)
        end
    end
  end

  defp interval_ms, do: Application.get_env(:homelab, :verify_route_interval_ms, 1_000)
end
