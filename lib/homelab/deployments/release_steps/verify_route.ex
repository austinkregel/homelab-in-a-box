defmodule Homelab.Deployments.ReleaseSteps.VerifyRoute do
  @moduledoc """
  Waits until Traefik gets an answer from the release's deployment over its route network
  (`Homelab.Deployments.RouteProbe`), and fails the release when it does not.

  Planned by a move onto a route network, before the previous container is removed, so a
  route that does not come up brings that container back. That is also why it is not
  `VerifyPublicUrl`: whether the public URL answers depends on DNS and on certificates,
  which are no reason to undo a move, while this asks Traefik directly.

  Traefik's Swarm provider looks for changes every 15 seconds, so an answer can take a
  while after the container is up.

  No `compensate/2`: asking creates nothing to undo.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Deployments
  alias Homelab.Deployments.RouteProbe

  @impl true
  def run(step, _ctx) do
    deployment = Deployments.get_deployment!(step.resource_handle["deployment_id"])
    poll(deployment, System.monotonic_time(:millisecond) + timeout_ms())
  end

  # The reason reported is the last one: what is wrong by the end is what is worth acting on.
  defp poll(deployment, deadline) do
    case RouteProbe.check(deployment) do
      {:ok, hosts} ->
        {:ok, %{"deployment_id" => deployment.id, "hosts" => hosts}}

      {:error, message} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, message}
        else
          Process.sleep(interval_ms())
          poll(deployment, deadline)
        end
    end
  end

  defp timeout_ms, do: Application.get_env(:homelab, :verify_route_timeout_ms, 60_000)
  defp interval_ms, do: Application.get_env(:homelab, :verify_route_interval_ms, 1_000)
end
