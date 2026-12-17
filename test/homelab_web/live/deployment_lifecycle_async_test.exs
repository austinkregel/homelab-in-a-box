defmodule HomelabWeb.DeploymentLifecycleAsyncTest do
  @moduledoc """
  Stop and Restart wait on the orchestrator, and on Swarm that wait lasts until Swarm's
  verdict on the update: stop-first, then the new task's health, which can take minutes.
  The pages that offer these controls (the deployment page, Apps and a space) keep
  answering while it runs, show the control as pending, and say how it ended. Start
  plans a release, and the page says it was planned or why it could not be.

  The orchestrator call is held on a message from the test, so "while it runs" is a
  state the test controls rather than a race it hopes to catch.
  """

  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.Releases

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    Homelab.Mocks.DnsProvider
    |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)

    space = insert(:tenant, name: "Media", slug: "media")
    plex = insert(:app_template, name: "Plex")

    running =
      insert(:deployment,
        tenant: space,
        app_template: plex,
        status: :running,
        external_id: "plex_container"
      )

    stopped =
      insert(:deployment,
        tenant: space,
        app_template: insert(:app_template, name: "Sonarr"),
        status: :stopped,
        external_id: nil
      )

    {:ok, space: space, running: running, stopped: stopped}
  end

  # The orchestrator call blocks until the test sends `{:release, reply}`, and tells the
  # test which process is waiting.
  defp hold(callback) do
    test = self()

    stub(Homelab.Mocks.Orchestrator, callback, fn _arg ->
      send(test, {:held, callback, self()})

      receive do
        {:release, reply} -> reply
      end
    end)
  end

  defp release(pid, reply), do: send(pid, {:release, reply})

  # A template that requires env the deployment does not set: its spec cannot be built,
  # so a Start of it is refused before a release is planned.
  defp unbuildable(deployment) do
    deployment
    |> Homelab.Repo.preload(:app_template)
    |> Map.fetch!(:app_template)
    |> Ecto.Changeset.change(required_env: ["API_KEY"])
    |> Homelab.Repo.update!()
  end

  # Clicks from another process: a page that runs the call in its own process does not
  # reply to the click until the call returns.
  defp click_and_go_on(view, selector) do
    Task.async(fn -> view |> element(selector) |> render_click() end)
  end

  defp answers?(view) do
    _ = :sys.get_state(view.pid, 1_000)
    true
  catch
    :exit, {:timeout, _} -> false
  end

  describe "deployment page" do
    test "Restart runs off the page, shows Restarting… and then how it ended", %{
      conn: conn,
      running: dep
    } do
      hold(:restart)
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      click = click_and_go_on(view, "#restart-deployment")
      assert_receive {:held, :restart, held}

      assert answers?(view), "the page stopped answering while Swarm decided"
      assert has_element?(view, "#restart-deployment[disabled]", "Restarting…")
      assert has_element?(view, "#stop-deployment[disabled]")
      Task.await(click)

      release(held, :ok)
      render_async(view)

      assert has_element?(view, "#flash-info", "Plex restarted.")
      assert Deployments.get_deployment!(dep.id).status == :deploying
    end

    test "a failed Restart says why", %{conn: conn, running: dep} do
      hold(:restart)
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      click = click_and_go_on(view, "#restart-deployment")
      assert_receive {:held, :restart, held}
      Task.await(click)

      release(held, {:error, {:update_not_completed, "plex_container", "rollback_paused", nil}})
      render_async(view)

      assert has_element?(view, "#flash-error", "Failed to restart Plex")
      assert has_element?(view, "#flash-error", "rollback_paused")
      assert has_element?(view, "#restart-deployment:not([disabled])", "Restart")
    end

    test "Start plans a release and says so", %{conn: conn, stopped: dep} do
      expect(Homelab.Mocks.Orchestrator, :deploy, 0, fn _spec -> {:ok, "never"} end)
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      view |> element("#start-deployment") |> render_click()
      render_async(view)

      assert %{plan: %{"kind" => "start"}} = Releases.driving_release(dep.id)
      assert has_element?(view, "#flash-info", "Sonarr: release planned, watch the Releases tab.")
      assert has_element?(view, "#start-deployment:not([disabled])")
    end

    test "a Start that cannot be planned says why", %{conn: conn, stopped: dep} do
      unbuildable(dep)
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      view |> element("#start-deployment") |> render_click()
      render_async(view)

      assert has_element?(view, "#flash-error", "Failed to start Sonarr")
      assert has_element?(view, "#flash-error", "missing_required_env")
      assert Releases.driving_release(dep.id) == nil
    end

    test "Start on a donor with containers in its namespace says a release was planned", %{
      conn: conn,
      space: space
    } do
      donor =
        insert(:deployment,
          tenant: space,
          app_template:
            insert(:app_template,
              name: "Gluetun",
              netns_donor_kind: "gluetun",
              exposure_mode: :service,
              ports: [%{"internal" => 8000, "role" => "other"}]
            ),
          domain: nil,
          status: :stopped,
          external_id: "gluetun_container"
        )

      {:ok, child} =
        Deployments.create_deployment(%{
          tenant_id: space.id,
          app_template_id:
            insert(:app_template,
              name: "Radarr",
              exposure_mode: :public,
              ports: [%{"internal" => 7878, "role" => "web"}]
            ).id,
          network_parent_id: donor.id,
          domain: "radarr.example.com"
        })

      {:ok, _child} = Deployments.update_deployment(child, %{external_id: "radarr_container"})
      expect(Homelab.Mocks.Orchestrator, :deploy, 0, fn _spec -> {:ok, "never"} end)

      {:ok, view, _html} = live(conn, ~p"/deployments/#{donor.id}")
      view |> element("#start-deployment") |> render_click()
      render_async(view)

      assert has_element?(
               view,
               "#flash-info",
               "Gluetun: release planned, watch the Releases tab."
             )
    end

    test "Stop runs off the page and shows Stopping…", %{conn: conn, running: dep} do
      hold(:undeploy)
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      click = click_and_go_on(view, "#stop-deployment")
      assert_receive {:held, :undeploy, held}

      assert answers?(view), "the page stopped answering while the container stopped"
      assert has_element?(view, "#stop-deployment[disabled]", "Stopping…")
      assert has_element?(view, "#restart-deployment[disabled]")
      Task.await(click)

      release(held, :ok)
      render_async(view)

      assert has_element?(view, "#flash-info", "Plex stopped.")
      assert Deployments.get_deployment!(dep.id).status == :stopped
    end

    test "a second click while one runs is refused, not run twice", %{conn: conn, running: dep} do
      hold(:restart)
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      click = click_and_go_on(view, "#restart-deployment")
      assert_receive {:held, :restart, held}
      Task.await(click)

      render_hook(view, "stop", %{})

      refute_received {:held, :undeploy, _}
      assert has_element?(view, "#flash-error", "Plex is already restarting.")

      release(held, :ok)
      render_async(view)
    end
  end

  defp page_path(:apps, _space), do: ~p"/apps"
  defp page_path(:space, space), do: ~p"/spaces/#{space.id}"

  for page <- [:apps, :space] do
    describe "#{page} page" do
      setup %{space: space} do
        {:ok, path: page_path(unquote(page), space)}
      end

      test "Restart runs off the page, shows Restarting… and then how it ended", %{
        conn: conn,
        path: path,
        running: dep
      } do
        hold(:restart)
        {:ok, view, _html} = live(conn, path)

        click = click_and_go_on(view, "#app-#{dep.id}-restart")
        assert_receive {:held, :restart, held}

        assert answers?(view), "the page stopped answering while Swarm decided"
        assert has_element?(view, "#app-#{dep.id}-restart[disabled]", "Restarting…")
        assert has_element?(view, "#app-#{dep.id}-stop[disabled]")
        Task.await(click)

        release(held, :ok)
        render_async(view)

        assert has_element?(view, "#flash-info", "Plex restarted.")
      end

      test "a failed Restart says why", %{conn: conn, path: path, running: dep} do
        hold(:restart)
        {:ok, view, _html} = live(conn, path)

        click = click_and_go_on(view, "#app-#{dep.id}-restart")
        assert_receive {:held, :restart, held}
        Task.await(click)

        release(held, {:error, {:update_rolled_back, "plex_container", ["t1: failed: exit 1"]}})
        render_async(view)

        assert has_element?(view, "#flash-error", "Failed to restart Plex")
        assert has_element?(view, "#flash-error", "update_rolled_back")
        assert has_element?(view, "#app-#{dep.id}-restart:not([disabled])", "Restart")
      end

      test "Start plans a release and says so", %{conn: conn, path: path, stopped: dep} do
        expect(Homelab.Mocks.Orchestrator, :deploy, 0, fn _spec -> {:ok, "never"} end)
        {:ok, view, _html} = live(conn, path)

        view |> element("#app-#{dep.id}-start") |> render_click()
        render_async(view)

        assert %{plan: %{"kind" => "start"}} = Releases.driving_release(dep.id)

        assert has_element?(
                 view,
                 "#flash-info",
                 "Sonarr: release planned, watch the Releases tab."
               )
      end

      test "a Start that cannot be planned says why", %{conn: conn, path: path, stopped: dep} do
        unbuildable(dep)
        {:ok, view, _html} = live(conn, path)

        view |> element("#app-#{dep.id}-start") |> render_click()
        render_async(view)

        assert has_element?(view, "#flash-error", "Failed to start Sonarr")
        assert has_element?(view, "#flash-error", "missing_required_env")
      end

      test "Stop runs off the page and shows Stopping…", %{conn: conn, path: path, running: dep} do
        hold(:undeploy)
        {:ok, view, _html} = live(conn, path)

        click = click_and_go_on(view, "#app-#{dep.id}-stop")
        assert_receive {:held, :undeploy, held}

        assert answers?(view), "the page stopped answering while the container stopped"
        assert has_element?(view, "#app-#{dep.id}-stop[disabled]", "Stopping…")
        Task.await(click)

        release(held, :ok)
        render_async(view)

        assert has_element?(view, "#flash-info", "Plex stopped.")
      end
    end
  end
end
