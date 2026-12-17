defmodule HomelabWeb.DeploymentMemberAccessTest do
  @moduledoc """
  A deployment's page is open to members, to read: its overview, topology, traffic, logs,
  settings, environment, volumes, backups and releases. Starting, stopping, restarting,
  re-running, deleting, backing up and every editor on the page are an administrator's:
  a member is not offered those controls, and the server refuses each of those events from
  a member with an error flash, leaving the deployment and its container as they were.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Backups
  alias Homelab.Deployments
  alias Homelab.Deployments.Releases

  setup :set_mox_global
  setup :verify_on_exit!

  @refused "Only an administrator can change or control a deployment."

  setup do
    test_pid = self()

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn ->
      send(test_pid, {:orchestrator, :list_volumes})
      {:ok, []}
    end)
    |> stub(:undeploy, fn id ->
      send(test_pid, {:orchestrator, :undeploy, id})
      :ok
    end)
    |> stub(:deploy, fn _spec ->
      send(test_pid, {:orchestrator, :deploy})
      {:ok, "recreated_container"}
    end)
    |> stub(:restart, fn id ->
      send(test_pid, {:orchestrator, :restart, id})
      :ok
    end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    template = insert(:app_template, name: "Nextcloud", default_env: %{"APP_ENV" => "prod"})

    deployment =
      insert(:deployment,
        app_template: template,
        status: :running,
        external_id: "member_container",
        env_overrides: %{"APP_ENV" => "prod"},
        volumes_override: [%{"container_path" => "/data", "type" => "volume"}]
      )

    stopped =
      insert(:deployment, app_template: template, status: :stopped, external_id: nil)

    {:ok, deployment: deployment, stopped: stopped}
  end

  defp unchanged!(deployment) do
    Deployments.get_deployment!(deployment.id)
  end

  describe "a member" do
    setup %{conn: conn} do
      {:ok, conn: log_in_user(conn, insert(:user, role: :member))}
    end

    test "can open every tab", %{conn: conn, deployment: dep} do
      for tab <- ~w(overview settings topology traffic logs environment volumes backups releases) do
        {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=#{tab}")
        assert has_element?(view, "#deployment-tab-#{tab}[aria-current=page]"), tab
      end
    end

    test "is offered Open and the certificate re-check but no lifecycle action", %{
      conn: conn,
      deployment: dep,
      stopped: stopped
    } do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      refute has_element?(view, "#restart-deployment")
      refute has_element?(view, "#stop-deployment")
      refute has_element?(view, "#overview-redeploy")
      refute has_element?(view, "#delete-deployment")
      assert has_element?(view, "#recheck-tls")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{stopped.id}")
      refute has_element?(view, "#start-deployment")
    end

    test "is not offered an editor or an action on any tab", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=settings")
      assert has_element?(view, "#settings-tab")
      refute has_element?(view, "#settings-edit")
      refute has_element?(view, "#settings-delete")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=environment")
      assert has_element?(view, "#env-table")
      refute has_element?(view, "#env-edit")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=volumes")
      assert has_element?(view, "#volume-mount-0")
      refute has_element?(view, "#volumes-edit")
      refute has_element?(view, "#volumes-add")
      refute has_element?(view, "#volume-mount-0-menu")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=backups")
      assert has_element?(view, "#backups-tab")
      refute has_element?(view, "#backup-now")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=releases")
      assert has_element?(view, "#releases-tab")
      refute has_element?(view, "#releases-redeploy")
    end

    test "is refused Stop, and the container keeps running", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      render_hook(view, "stop", %{})

      refute_received {:orchestrator, :undeploy, _}
      assert %{status: :running, external_id: "member_container"} = unchanged!(dep)
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused Start, and nothing is deployed", %{conn: conn, stopped: stopped} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{stopped.id}")

      render_hook(view, "start", %{})

      refute_received {:orchestrator, :deploy}
      assert %{status: :stopped} = unchanged!(stopped)
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused Restart", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      render_hook(view, "restart", %{})

      refute_received {:orchestrator, :restart, _}
      assert %{status: :running} = unchanged!(dep)
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused Re-run deploy, and no release is planned", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      render_hook(view, "redeploy", %{})

      assert Releases.list_releases_for_deployment(dep.id) == []
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused Delete, and the deployment and its container stay", %{
      conn: conn,
      deployment: dep
    } do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      render_hook(view, "delete", %{})

      refute_received {:orchestrator, :undeploy, _}
      assert {:ok, _} = Deployments.get_deployment(dep.id)
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused Back up now, and no run is queued", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=backups")

      render_hook(view, "trigger_backup", %{})

      assert Backups.list_backup_jobs_for_deployment(dep.id) == []
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused an environment save, and the variables stay", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=environment")

      render_hook(view, "save_env", %{
        "env" => %{"0" => %{"key" => "APP_ENV", "value" => "member-was-here"}}
      })

      assert %{env_overrides: %{"APP_ENV" => "prod"}} = unchanged!(dep)
      assert has_element?(view, "#flash-error", @refused)
    end

    test "is refused the environment editor", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=environment")

      render_hook(view, "start_env_edit", %{})

      assert has_element?(view, "#flash-error", @refused)
      refute has_element?(view, "#env-form")
    end

    test "is refused a settings save, and the configuration stays", %{
      conn: conn,
      deployment: dep
    } do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=settings")

      render_hook(view, "start_settings_edit", %{})
      render_hook(view, "save_settings", %{"settings" => %{"memory_mb" => "1024"}})

      assert %{resource_limits_override: nil} = unchanged!(dep)
      assert has_element?(view, "#flash-error", @refused)
      refute has_element?(view, "#settings-cancel")
    end

    test "is refused the volumes editor and a volumes save", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=volumes")

      render_hook(view, "start_volumes_edit", %{})

      render_hook(view, "save_volumes", %{
        "volumes" => %{
          "0" => %{"container_path" => "/data", "type" => "bind", "source" => "/srv/member"}
        }
      })

      assert %{volumes_override: [%{"container_path" => "/data", "type" => "volume"}]} =
               unchanged!(dep)

      refute_received {:orchestrator, :list_volumes}
      assert has_element?(view, "#flash-error", @refused)
      refute has_element?(view, "#volumes-form")
    end

    test "can still switch tabs, read logs and re-check the certificate", %{
      conn: conn,
      deployment: dep
    } do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      render_click(view, "switch_tab", %{"tab" => "logs"})
      assert_patched(view, ~p"/deployments/#{dep.id}?tab=logs")

      render_hook(view, "refresh_logs", %{})
      render_hook(view, "set_traffic_window", %{"minutes" => "180"})
      render_hook(view, "recheck_tls", %{})

      refute has_element?(view, "#flash-error")
    end
  end

  describe "an administrator" do
    test "is offered the lifecycle actions and every editor", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")
      assert has_element?(view, "#restart-deployment")
      assert has_element?(view, "#stop-deployment")
      assert has_element?(view, "#overview-redeploy")
      assert has_element?(view, "#delete-deployment")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=settings")
      assert has_element?(view, "#settings-edit")
      assert has_element?(view, "#settings-delete")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=environment")
      assert has_element?(view, "#env-edit")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=volumes")
      assert has_element?(view, "#volumes-edit")
      assert has_element?(view, "#volume-mount-0-menu")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=backups")
      assert has_element?(view, "#backup-now")

      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}?tab=releases")
      assert has_element?(view, "#releases-redeploy")
    end

    test "stops a deployment", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      render_click(view, "stop", %{})
      render_async(view)

      assert has_element?(view, "#flash-info", "#{dep.app_template.name} stopped.")
      assert %{status: :stopped} = unchanged!(dep)
    end
  end
end
