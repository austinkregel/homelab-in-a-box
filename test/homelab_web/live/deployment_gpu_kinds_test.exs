defmodule HomelabWeb.DeploymentGpuKindsTest do
  @moduledoc """
  The GPU rows of a deployment's Settings editor and what they say about the swarm.

  The "Swarm resource kind" row and its notice apply only under Docker Swarm, decided by
  `Homelab.Config.orchestrator/0`. Under Swarm the editor reads which kinds the nodes
  advertise; a read that fails, or a `/nodes` answer that is not a list of nodes, is
  shown as that failure, never as "no node advertises a GPU".
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    previous_orchestrator = Application.get_env(:homelab, :orchestrator)
    previous_client = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, previous_orchestrator)
      Application.put_env(:homelab, :docker_client, previous_client)
    end)

    deployment =
      insert(:deployment,
        status: :stopped,
        resource_limits_override: %{"gpu" => %{"vendor" => "nvidia", "count" => 1}}
      )

    %{deployment: deployment}
  end

  defp on_orchestrator(module), do: Application.put_env(:homelab, :orchestrator, module)

  # Every daemon read is reported to the test; `/nodes` answers `nodes`.
  defp daemon_answers(nodes) do
    test = self()

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/nodes", _opts ->
        send(test, :nodes_read)
        nodes

      path, _opts ->
        {:error, {:not_found, path}}
    end)
  end

  defp open_settings(conn, deployment) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}")
    render_click(view, "switch_tab", %{"tab" => "settings"})
    view
  end

  defp open_editor(conn, deployment) do
    view = open_settings(conn, deployment)
    render_click(view, "start_settings_edit", %{})
    view
  end

  describe "on Docker Engine" do
    setup do
      on_orchestrator(Homelab.Orchestrators.DockerEngine)
      :ok
    end

    test "never reads the swarm's nodes and shows no Swarm-only row", %{
      conn: conn,
      deployment: deployment
    } do
      daemon_answers({:error, {:server_error, 503, "This node is not a swarm manager."}})

      view = open_editor(conn, deployment)

      assert has_element?(view, "#settings-gpu-count")
      assert has_element?(view, "#settings-gpu-devices")
      refute has_element?(view, "#settings-row-gpu-kind")
      refute has_element?(view, "#settings-gpu-swarm")
      refute has_element?(view, "#settings-gpu-kinds-error")
      refute_received :nodes_read
    end
  end

  describe "on Docker Swarm" do
    setup do
      on_orchestrator(Homelab.Orchestrators.DockerSwarm)
      :ok
    end

    test "a failed read of the nodes is shown with the daemon's reason", %{
      conn: conn,
      deployment: deployment
    } do
      daemon_answers({:error, {:server_error, 503, "This node is not a swarm manager."}})

      view = open_editor(conn, deployment)

      assert_received :nodes_read

      assert has_element?(
               view,
               "#settings-gpu-kinds-error",
               "Couldn't read GPU support from Docker"
             )

      assert has_element?(view, "#settings-gpu-kinds-error", "This node is not a swarm manager.")

      refute has_element?(
               view,
               "#settings-gpu-swarm",
               "No node in this swarm currently advertises a GPU"
             )
    end

    test "a /nodes answer that is not a list of nodes is shown as that, not as no GPU", %{
      conn: conn,
      deployment: deployment
    } do
      daemon_answers({:ok, %{"message" => "page not found"}})

      view = open_editor(conn, deployment)

      assert has_element?(
               view,
               "#settings-gpu-kinds-error",
               "Couldn't read GPU support from Docker"
             )

      assert has_element?(view, "#settings-gpu-kinds-error", "unexpected_nodes_body")

      refute has_element?(
               view,
               "#settings-gpu-swarm",
               "No node in this swarm currently advertises a GPU"
             )
    end

    test "nodes that were read and advertise no GPU say so", %{
      conn: conn,
      deployment: deployment
    } do
      daemon_answers({:ok, [%{"ID" => "cpu-only"}]})

      view = open_editor(conn, deployment)

      assert has_element?(view, "#settings-gpu-kinds-none")
      refute has_element?(view, "#settings-gpu-kinds-error")
    end

    test "the kinds the nodes advertise are listed and offered", %{
      conn: conn,
      deployment: deployment
    } do
      daemon_answers(
        {:ok,
         [
           %{
             "ID" => "gpu-node",
             "Description" => %{
               "Resources" => %{
                 "GenericResources" => [
                   %{"NamedResourceSpec" => %{"Kind" => "NVIDIA-GPU", "Value" => "GPU-1"}}
                 ]
               }
             }
           }
         ]}
      )

      view = open_editor(conn, deployment)

      assert has_element?(view, "#settings-gpu-kinds-advertised", "NVIDIA-GPU")
      assert has_element?(view, "#gpu-kinds option[value='NVIDIA-GPU']")
      refute has_element?(view, "#settings-gpu-kinds-none")
    end

    test "before the editor opens, nothing is claimed about the nodes", %{
      conn: conn,
      deployment: deployment
    } do
      daemon_answers({:ok, [%{"ID" => "cpu-only"}]})

      view = open_settings(conn, deployment)

      assert has_element?(view, "#settings-gpu-kind-value")

      refute has_element?(
               view,
               "#settings-gpu-swarm",
               "No node in this swarm currently advertises a GPU"
             )

      refute has_element?(view, "#settings-gpu-kinds-none")
      refute has_element?(view, "#settings-gpu-kinds-error")
      refute_received :nodes_read
    end
  end
end
