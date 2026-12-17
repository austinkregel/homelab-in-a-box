defmodule HomelabWeb.TopologyStatusTest do
  @moduledoc """
  The status a topology node shows is the deployment's own: a container being torn down
  is not one that is stopped, and one being rolled out is not one waiting to start.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias HomelabWeb.Topology

  defp node_for(status) do
    deployment = %Homelab.Deployments.Deployment{
      id: 7,
      status: status,
      domain: nil,
      image_override: nil,
      ports_override: nil,
      exposure_mode_override: nil,
      app_template: %Homelab.Catalog.AppTemplate{
        id: 1,
        name: "Thing",
        slug: "thing",
        image: "nginx:1.27",
        ports: [],
        exposure_mode: :public
      }
    }

    %{nodes: nodes} = Topology.from_tenant([deployment])
    Enum.find(nodes, &(&1.id == "dep-7"))
  end

  defp rendered_status(status) do
    html =
      render_component(&Topology.topology/1, id: "topo", nodes: [node_for(status)], edges: [])

    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#topo-node-dep-7 span.flex-none > span.hl-subtle")
    |> LazyHTML.text()
  end

  test "a deployment being removed shows as Removing" do
    assert node_for(:removing).status == :removing
    assert rendered_status(:removing) =~ "Removing"
    refute rendered_status(:removing) =~ "Stopped"
  end

  test "a deployment being rolled out shows as Deploying" do
    assert node_for(:deploying).status == :deploying
    assert rendered_status(:deploying) =~ "Deploying"
    refute rendered_status(:deploying) =~ "Pending"
  end

  test "the statuses that already showed as themselves still do" do
    assert rendered_status(:pending) =~ "Pending"
    assert rendered_status(:stopped) =~ "Stopped"
    assert rendered_status(:failed) =~ "Failed"
  end
end
