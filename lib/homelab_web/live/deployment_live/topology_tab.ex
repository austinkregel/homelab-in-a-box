defmodule HomelabWeb.DeploymentLive.TopologyTab do
  @moduledoc """
  The Topology tab of a deployment: the deployment drawn in context with the other
  deployments in its space.
  """
  use HomelabWeb, :html

  attr :deployment, :map, required: true
  attr :siblings, :list, required: true

  def tab(assigns) do
    assigns =
      assign(assigns,
        topo: HomelabWeb.Topology.from_deployment(assigns.deployment, assigns.siblings),
        app_count: app_count(assigns.deployment, assigns.siblings)
      )

    ~H"""
    <div id="topology-tab" class="flex flex-col gap-6">
      <.page_header id="topology-header" title="Topology">
        <:fact>
          <span id="topology-app-count">
            {@app_count} {if(@app_count == 1, do: "app", else: "apps")} in {@deployment.tenant.name}
          </span>
        </:fact>
      </.page_header>
      <.topology
        id="topology-graph"
        nodes={@topo.nodes}
        edges={@topo.edges}
        highlight={@topo.highlight}
      />
    </div>
    """
  end

  # The deployment and every other deployment in its space, counted once each.
  defp app_count(deployment, siblings) do
    length([deployment | Enum.reject(siblings, &(&1.id == deployment.id))])
  end
end
