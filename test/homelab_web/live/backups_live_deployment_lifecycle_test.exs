defmodule HomelabWeb.BackupsLiveDeploymentLifecycleTest do
  @moduledoc """
  The Backups page has a coverage row and a Back up now entry for every deployment, and
  follows deployments created or deleted after it opened.

  It re-read coverage only when a backup job changed. A deployment created with no job
  was missing from the coverage and the menu, and a deleted one stayed in both, with
  the jobs deleted along with it still in History, until something else changed or the
  page was reloaded.
  """
  use HomelabWeb.ConnCase, async: false
  use Oban.Testing, repo: Homelab.ObanRepo

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    :ok
  end

  defp clean_template(slug) do
    insert(:app_template,
      slug: slug,
      required_env: [],
      default_env: %{},
      volumes: [],
      ports: []
    )
  end

  defp assert_listed(view, deployment_id) do
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#coverage-#{deployment_id}")

    view |> element("#backup-now-button") |> render_click()
    assert has_element?(view, "#backup-now-#{deployment_id}")
    refute has_element?(view, "#backup-dropdown-empty")
  end

  test "a deployment created after the page opened is in the coverage and the menu", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/backups")

    {:ok, deployment} =
      Deployments.create_deployment(%{
        tenant_id: insert(:tenant).id,
        app_template_id: clean_template("created-later").id
      })

    assert_listed(view, deployment.id)
  end

  test "a deployment created through a release after the page opened is in the coverage and the menu",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/backups")

    {:ok, %{deployment: deployment}} =
      Deployments.create_and_deploy_release(%{
        tenant_id: insert(:tenant).id,
        app_template_id: clean_template("released-later").id
      })

    assert_listed(view, deployment.id)
  end

  describe "a deployment deleted after the page opened" do
    setup do
      deployment = insert(:deployment, app_template: clean_template("leaving"), external_id: nil)

      job =
        insert(:backup_job,
          deployment: deployment,
          status: :completed,
          completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        )

      %{deployment: deployment, job: job}
    end

    test "leaves the coverage, the menu and History when destroyed", %{
      conn: conn,
      deployment: deployment,
      job: job
    } do
      {:ok, view, _html} = live(conn, ~p"/backups")
      assert has_element?(view, "#coverage-#{deployment.id}")
      assert has_element?(view, "#backup-#{job.id}")

      {:ok, _} = Deployments.destroy_deployment(deployment)

      assert_gone(view, deployment, job)
    end

    test "leaves the coverage, the menu and History when its row is deleted", %{
      conn: conn,
      deployment: deployment,
      job: job
    } do
      {:ok, view, _html} = live(conn, ~p"/backups")
      assert has_element?(view, "#coverage-#{deployment.id}")

      {:ok, _} = Deployments.delete_deployment(deployment)

      assert_gone(view, deployment, job)
    end
  end

  defp assert_gone(view, deployment, job) do
    _ = :sys.get_state(view.pid)
    refute has_element?(view, "#coverage-#{deployment.id}")
    refute has_element?(view, "#backup-#{job.id}")

    view |> element("#backup-now-button") |> render_click()
    refute has_element?(view, "#backup-now-#{deployment.id}")
  end
end
