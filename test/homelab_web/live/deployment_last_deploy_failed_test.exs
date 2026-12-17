defmodule HomelabWeb.DeploymentLastDeployFailedTest do
  @moduledoc """
  A deploy that fails and rolls back leaves the previous container running, and the row
  keeps saying `:running`. The Overview still has to say the deploy failed, and why,
  until a later release succeeds.
  """
  use HomelabWeb.ConnCase, async: false

  # The failing release logs its rollback.
  @moduletag :capture_log

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases}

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
    |> stub(:get_service, fn id -> {:ok, %{id: id, state: :running, health: :healthy}} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 5)

    on_exit(fn ->
      Application.delete_env(:homelab, :ingress_proxy_ensurer)
      Application.delete_env(:homelab, :await_health_interval_ms)
    end)

    template =
      insert(:app_template,
        slug: "web",
        image: "web:2",
        required_env: [],
        default_env: %{},
        volumes: [],
        ports: []
      )

    deployment =
      insert(:deployment,
        app_template: template,
        domain: nil,
        status: :running,
        external_id: "web-old"
      )

    %{deployment: deployment}
  end

  defp open(conn, deployment) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=overview")
    view
  end

  defp run_config_change(deployment) do
    {:ok, release} = Deployments.reconverge_release(Deployments.get_deployment!(deployment.id))
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  test "a rolled-back deploy is shown until a later one succeeds", %{
    conn: conn,
    deployment: deployment
  } do
    stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec ->
      {:error, {:pull_failed, "web:2", :registry_unavailable}}
    end)

    failed = run_config_change(deployment)
    assert failed.status == :rolled_back

    view = open(conn, deployment)

    assert Deployments.get_deployment!(deployment.id).status == :running
    assert has_element?(view, "#overview-state", "Running")
    assert has_element?(view, "#last-deploy-failed[role=alert]", "pull_failed")
    assert has_element?(view, "#last-deploy-failed", "registry_unavailable")
    assert has_element?(view, "#last-deploy-failed", "The previous version is still running.")
    refute has_element?(view, "#release-failure")

    view |> element("#last-deploy-failed-releases") |> render_click()
    assert has_element?(view, "#releases-tab")

    # A settled release keeps its lease until the TTL runs out, and the next release for
    # the deployment waits for it. Dropping it stands in for that wait.
    :ok = Releases.clear_lease(failed.id, "t")
    stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:ok, "web-new"} end)

    succeeded = run_config_change(deployment)
    assert succeeded.status == :running

    view = open(conn, deployment)
    refute has_element?(view, "#last-deploy-failed")
  end

  test "a rolled-back first deploy, with nothing running, gets no such notice", %{
    conn: conn,
    deployment: deployment
  } do
    {:ok, _} = Deployments.update_deployment(deployment, %{status: :pending, external_id: nil})

    stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec ->
      {:error, {:pull_failed, "web:2", :registry_unavailable}}
    end)

    {:ok, release} = Deployments.deploy_release(Deployments.get_deployment!(deployment.id))
    ReleaseRunner.run(release.id, owner: "t")

    view = open(conn, deployment)

    refute has_element?(view, "#last-deploy-failed")
    assert has_element?(view, "#release-failure", "pull_failed")
  end
end
