defmodule HomelabWeb.DeploymentLive.TopologyTab do
  @moduledoc """
  The Topology tab of a deployment: the deployment drawn in context with the other
  deployments in its space.
  """
  use HomelabWeb, :html

  attr :deployment, :map, required: true
  attr :siblings, :list, required: true

  def tab(assigns) do
    ~H"""
    <div id="topology-tab" class="space-y-4">
      <div id="topology-graph" class="rounded-lg bg-base-100 border border-base-content/5 p-4">
        <h3 class="text-sm font-semibold text-base-content mb-4">Infrastructure Topology</h3>
        <p class="text-xs text-base-content/40 mb-6">
          Showing {@deployment.app_template.name} in context with {length(@siblings)} deployment(s) in this space.
        </p>
        <% topo = HomelabWeb.Topology.from_deployment(@deployment, @siblings) %>
        <.topology
          nodes={topo.nodes}
          edges={topo.edges}
          highlight={topo[:highlight]}
        />
      </div>
    </div>
    """
  end
end
