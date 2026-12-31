defmodule Homelab.Deployments.ReleaseSteps.EnsureRouteNetwork do
  @moduledoc """
  Makes one deployment's route network and puts Traefik on it, before the release stops or
  replaces anything (`Homelab.Deployments.RouteNetwork`).

  Traefik resolves a container's address when the container starts, on the network its label
  names. So the network has to exist, with Traefik on it, by then: the container step
  attaches the container to it before starting it, and the route works from the first
  request.

  Fails the release when the network cannot be made or Traefik cannot join it. Nothing has
  been stopped yet, so the previous container keeps serving. There is no other network to
  put the app on: sharing one is what a route network is there to avoid.

  Compensation removes the network when no container is on it: a first deploy that failed,
  or a move that put the app back on the network it came from. One the previous container
  is on stays.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  require Logger

  alias Homelab.Deployments
  alias Homelab.Deployments.ReleaseSteps.Conditions
  alias Homelab.Deployments.RouteNetwork

  @impl true
  def skip?(_step, ctx) do
    Conditions.all(ctx.facts, [{:carries_route?, "Traefik routes nothing to its container"}])
  end

  @impl true
  def run(step, _ctx) do
    deployment = Deployments.get_deployment!(step.resource_handle["deployment_id"])
    network = RouteNetwork.name(deployment)

    case RouteNetwork.prepare(network) do
      :ok -> {:ok, %{"deployment_id" => deployment.id, "network" => network}}
      {:error, reason} -> {:error, describe(network, reason)}
    end
  end

  defp describe(network, {:no_addresses_left, _network, message, doc}) do
    "Docker has no addresses left for the network #{network}: \"#{message}\". " <>
      "How to add more: #{doc}"
  end

  defp describe(network, reason), do: {:route_network_not_ready, network, reason}

  @impl true
  def compensate(%{resource_handle: %{"network" => network}}, _ctx) do
    with {:error, reason} <- RouteNetwork.remove_if_unused(network) do
      Logger.info("[ensure_route_network] #{network} not removed: #{inspect(reason)}")
      :ok
    end
  end

  def compensate(_step, _ctx), do: :ok
end
