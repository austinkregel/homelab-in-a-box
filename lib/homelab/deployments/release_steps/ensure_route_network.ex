defmodule Homelab.Deployments.ReleaseSteps.EnsureRouteNetwork do
  @moduledoc """
  Makes one deployment's route network and puts Traefik on it, before the release stops or
  replaces anything (`Homelab.Deployments.RouteNetwork`).

  Traefik resolves a container's address when the container starts, on the network its label
  names. So the network has to exist, with Traefik on it, by then: the container step
  attaches the container to it before starting it, and the route works from the first
  request.

  A network that no app's container is on, because the app was stopped, is made again when
  its addresses are not in the part of HIAB's range for apps any more (`NetworkRange.renew/1`).

  Fails the release when the network cannot be made or Traefik cannot join it. Nothing has
  been stopped yet, so the previous container keeps serving. There is no other network to
  put the app on: sharing one is what a route network is there to avoid.

  When it is for want of addresses, the step records that as its `"failure"`, for a move
  onto a route network (`Homelab.Deployments.RouteMove`): `"range"` when HIAB's range has
  none, or it cannot be told, and `"docker"` when Docker chooses and has none.

  Compensation removes the network when no container is on it: a first deploy that failed,
  or a move that put the app back on the network it came from. One the previous container
  is on stays.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  require Logger

  alias Homelab.Deployments
  alias Homelab.Deployments.{NetworkRange, Releases, RouteNetwork}
  alias Homelab.Deployments.ReleaseSteps.Conditions

  @impl true
  def skip?(_step, ctx) do
    Conditions.all(ctx.facts, [{:carries_route?, "Traefik routes nothing to its container"}])
  end

  @impl true
  def run(step, ctx) do
    deployment = Deployments.get_deployment!(step.resource_handle["deployment_id"])
    network = RouteNetwork.name(deployment)

    with :ok <- NetworkRange.renew(network), :ok <- RouteNetwork.prepare(network) do
      {:ok, %{"deployment_id" => deployment.id, "network" => network}}
    else
      {:error, reason} ->
        if failure = failure(reason) do
          Releases.record_step_handle(step, %{"failure" => failure}, lease: ctx[:lease_owner])
        end

        {:error, describe(network, reason)}
    end
  end

  # A text is what `NetworkRange` gives for addresses, and for nothing else.
  defp failure(message) when is_binary(message), do: "range"
  defp failure({:no_addresses_left, _network, _message, _doc}), do: "docker"
  defp failure(_reason), do: nil

  defp describe(_network, message) when is_binary(message), do: message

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
