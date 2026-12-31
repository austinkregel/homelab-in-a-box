defmodule HomelabWeb.DeploymentTabsTest do
  @moduledoc """
  Every tab of the deployment page, opened by its URL, renders its own panel and the
  key elements inside it. One describe per tab module under
  `HomelabWeb.DeploymentLive`.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments.Readiness
  alias Homelab.Deployments.Release
  alias Homelab.Deployments.Releases

  setup :set_mox_global
  setup :verify_on_exit!

  @tab_panels ~w(overview-tab settings-tab topology-tab traffic-tab logs-tab environment-tab
                 volumes-tab backups-tab releases-tab)

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:deploy, fn _spec -> {:ok, "recreated_container"} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    tenant = insert(:tenant)
    template = insert(:app_template)

    deployment =
      insert(:deployment,
        tenant: tenant,
        app_template: template,
        status: :running,
        external_id: "container_tabs"
      )

    {:ok, tenant: tenant, template: template, deployment: deployment}
  end

  defp open(conn, deployment, tab) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=#{tab}")
    view
  end

  # Only the panel the URL names is on the page.
  defp assert_only_panel(view, panel) do
    assert has_element?(view, "##{panel}")

    for other <- @tab_panels -- [panel] do
      refute has_element?(view, "##{other}")
    end
  end

  describe "overview tab" do
    test "renders the actions, certificate, checklist and details", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "overview")

      assert_only_panel(view, "overview-tab")
      assert has_element?(view, "#deployment-actions #stop-deployment")
      assert has_element?(view, "#deployment-actions #restart-deployment")
      assert has_element?(view, "#deployment-actions #overview-redeploy")
      assert has_element?(view, "#deployment-actions #delete-deployment")
      refute has_element?(view, "#start-deployment")
      assert has_element?(view, "#overview-certificate")
      assert has_element?(view, "#readiness-checklist")
      assert has_element?(view, "#overview-container")
      refute has_element?(view, "#deployment-error")
      refute has_element?(view, "#release-failure")
      refute has_element?(view, "#resource-usage")
    end

    test "is the panel shown when the URL names no tab", %{conn: conn, deployment: dep} do
      {:ok, view, _html} = live(conn, ~p"/deployments/#{dep.id}")

      assert_only_panel(view, "overview-tab")
    end

    test "lists every readiness gap under its own id, and no passing check", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "overview")

      for check <- Readiness.checks(dep) do
        gap? = check.status == :gap
        assert has_element?(view, "#readiness-checklist #readiness-#{check.key}") == gap?
        assert has_element?(view, "#readiness-fix-#{check.key}") == gap?
      end
    end

    test "a check's Fix button opens the tab that addresses it", %{conn: conn, deployment: dep} do
      Homelab.BackupTarget.confirm_recovery_key()
      gap = Enum.find(Readiness.checks(dep), &(&1.status == :gap))
      assert gap, "the factory deployment is expected to have at least one readiness gap"

      view = open(conn, dep, "overview")
      view |> element("#readiness-fix-#{gap.key}") |> render_click()

      assert_patched(view, ~p"/deployments/#{dep.id}?tab=#{gap.fix_tab}")
    end

    test "shows resource usage when the orchestrator reports stats", %{
      conn: conn,
      deployment: dep
    } do
      stub(Homelab.Mocks.Orchestrator, :stats, fn _id ->
        {:ok, %{cpu_percent: 12.0, memory_usage: 1_048_576, memory_limit: 4_194_304}}
      end)

      view = open(conn, dep, "overview")

      assert has_element?(view, "#resource-usage")
    end

    test "a failed deployment shows its error and offers Start", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      failed =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :failed,
          error_message: "container exited 1",
          domain: nil
        )

      view = open(conn, failed, "overview")

      assert has_element?(view, "#deployment-error", "container exited 1")
      assert has_element?(view, "#start-deployment")
      refute has_element?(view, "#stop-deployment")
      refute has_element?(view, "#restart-deployment")
      refute has_element?(view, "#overview-certificate")
    end

    test "a release stopped at a failed step is called out", %{conn: conn, deployment: dep} do
      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
      [step] = release.steps

      {:ok, _} = Releases.transition_step(step, :failed, [:pending], reason: {"error", "boom"})

      {:ok, _} = Releases.transition_release(release, :failed, Release.active_statuses())

      view = open(conn, dep, "overview")

      assert has_element?(view, "#release-failure", "boom")
    end

    test "Stop on the actions row stops the deployment", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "overview")

      view |> element("#stop-deployment") |> render_click()
      render_async(view)

      assert has_element?(view, "#start-deployment")
      refute has_element?(view, "#stop-deployment")
    end
  end

  describe "topology tab" do
    test "draws the deployment in its space", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "topology")

      assert_only_panel(view, "topology-tab")
      assert has_element?(view, "#topology-graph")
    end
  end

  describe "traffic tab" do
    test "a deployment with no domain says why there is nothing to meter", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      dep = insert(:deployment, tenant: tenant, app_template: template, domain: nil)

      view = open(conn, dep, "traffic")

      assert_only_panel(view, "traffic-tab")
      assert has_element?(view, "#traffic-unavailable")
      refute has_element?(view, "#traffic-window")
    end

    test "a routed deployment Traefik has not reported on yet shows the window and the empty state",
         %{conn: conn, deployment: dep} do
      bypass = Bypass.open()
      previous = Application.get_env(:homelab, Homelab.System.TraefikMetrics)

      Application.put_env(:homelab, Homelab.System.TraefikMetrics,
        metrics_url: "http://localhost:#{bypass.port}/metrics"
      )

      on_exit(fn ->
        if previous,
          do: Application.put_env(:homelab, Homelab.System.TraefikMetrics, previous),
          else: Application.delete_env(:homelab, Homelab.System.TraefikMetrics)
      end)

      Bypass.stub(bypass, "GET", "/metrics", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.resp(200, "")
      end)

      view = open(conn, dep, "traffic")

      assert_only_panel(view, "traffic-tab")
      assert has_element?(view, "#traffic-window")
      assert has_element?(view, "#traffic-requests .hl-metric-value")
      assert has_element?(view, "#traffic-unseen")
      refute has_element?(view, "#traffic-response-mix")
      refute has_element?(view, "#traffic-unavailable")
    end
  end

  describe "logs tab" do
    test "renders the viewer that carries the scroll hook, with its controls", %{
      conn: conn,
      deployment: dep
    } do
      stub(Homelab.Mocks.Orchestrator, :logs, fn _id, _opts ->
        {:ok, [%Homelab.Docker.LogLine{stream: :stdout, text: "ready"}]}
      end)

      view = open(conn, dep, "logs")
      _ = :sys.get_state(view.pid)

      assert_only_panel(view, "logs-tab")
      assert has_element?(view, "#logs-body[phx-hook]")
      assert has_element?(view, "#logs-body", "ready")
      assert has_element?(view, "#logs-follow")
      assert has_element?(view, "#logs-refresh")
    end

    test "Refresh fetches the logs again", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "logs")
      _ = :sys.get_state(view.pid)

      stub(Homelab.Mocks.Orchestrator, :logs, fn _id, _opts ->
        {:ok, [%Homelab.Docker.LogLine{stream: :stdout, text: "after refresh"}]}
      end)

      view |> element("#logs-refresh") |> render_click()
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#logs-body", "after refresh")
    end
  end

  describe "settings tab" do
    test "reads the configuration and opens the editor", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "settings")

      assert_only_panel(view, "settings-tab")
      assert has_element?(view, "#settings-edit")

      view |> element("#settings-edit") |> render_click()

      refute has_element?(view, "#settings-edit")
    end
  end

  describe "environment tab" do
    test "lists the merged variables with secrets masked", %{conn: conn, tenant: tenant} do
      template =
        insert(:app_template,
          default_env: %{"APP_ENV" => "production", "DB_PASSWORD" => "s3cret"}
        )

      dep =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          env_vars: env_vars(%{"EXTRA" => "yes"})
        )

      view = open(conn, dep, "environment")

      assert_only_panel(view, "environment-tab")
      assert has_element?(view, "#env-table #env-var-APP_ENV", "production")
      assert has_element?(view, "#env-table #env-var-EXTRA", "yes")
      assert has_element?(view, "#env-table #env-var-DB_PASSWORD")
      refute has_element?(view, "#env-var-DB_PASSWORD", "s3cret")
      assert has_element?(view, "#env-edit")
    end

    test "Edit opens the editor and Cancel returns to the table", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "environment")

      view |> element("#env-edit") |> render_click()

      assert has_element?(view, "#env-form")
      assert has_element?(view, "#env-add-var")
      refute has_element?(view, "#env-table")

      # Save lives in the save bar, which shows once a row differs from what is saved.
      refute has_element?(view, "#env-save")

      view
      |> form("#env-form", %{"env" => %{"0" => %{"value" => "edited"}}})
      |> render_change()

      assert has_element?(view, "#env-savebar #env-save[form=env-form]")
      assert has_element?(view, "#env-savebar #env-cancel")

      view |> element("#env-cancel") |> render_click()

      assert has_element?(view, "#env-table")
      refute has_element?(view, "#env-form")
    end
  end

  describe "volumes tab" do
    test "lists the mounts and opens the editor", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "volumes")

      assert_only_panel(view, "volumes-tab")
      assert has_element?(view, "#volumes-table", "/data")
      refute has_element?(view, "#volumes-empty")

      view |> element("#volumes-edit") |> render_click()

      assert has_element?(view, "#volumes-form #volume-row-0")
      assert has_element?(view, "#volumes-add")
      refute has_element?(view, "#volumes-table")

      view |> element("#volumes-add") |> render_click()
      assert has_element?(view, "#volume-row-1")
      assert has_element?(view, "#volumes-save")

      view |> element("#volumes-cancel") |> render_click()
      assert has_element?(view, "#volumes-table")
    end

    test "says so when nothing is mounted", %{conn: conn, tenant: tenant} do
      template = insert(:app_template, volumes: [])
      dep = insert(:deployment, tenant: tenant, app_template: template)

      view = open(conn, dep, "volumes")

      assert has_element?(view, "#volumes-empty")
    end
  end

  describe "backups tab" do
    test "lists each backup job and offers a backup now", %{conn: conn, deployment: dep} do
      job = insert(:backup_job, deployment: dep, status: :completed)

      view = open(conn, dep, "backups")

      assert_only_panel(view, "backups-tab")
      assert has_element?(view, "#backups-table #backup-job-#{job.id}", "Completed")
      assert has_element?(view, "#backup-now")
      refute has_element?(view, "#backups-empty")
    end

    test "says so when there are no backups, and Back up queues one", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep, "backups")

      assert has_element?(view, "#backups-empty")

      view |> element("#backup-now") |> render_click()

      assert [job] = Homelab.Backups.list_backup_jobs_for_deployment(dep.id)

      reopened = open(conn, dep, "backups")
      assert has_element?(reopened, "#backups-table #backup-job-#{job.id}")
      refute has_element?(reopened, "#backups-empty")
    end
  end

  describe "releases tab" do
    test "renders each release with its steps", %{conn: conn, deployment: dep} do
      {:ok, release} =
        Releases.plan_release(dep, [
          %{stage: :workload, type: :app_container},
          %{stage: :naming, type: :publish_dns}
        ])

      view = open(conn, dep, "releases")

      assert_only_panel(view, "releases-tab")
      assert has_element?(view, "#releases-redeploy")
      assert has_element?(view, "#release-#{release.id}")

      for step <- release.steps do
        assert has_element?(view, "#release-#{release.id} #release-step-#{step.id}")
      end

      refute has_element?(view, "#releases-empty")
    end

    test "says so when there are no releases", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "releases")

      assert has_element?(view, "#releases-empty")
      assert has_element?(view, "#releases-redeploy")
    end

    test "a companion shows the app release that provisions it", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      app = insert(:deployment, tenant: tenant, app_template: template, status: :failed)
      companion = insert(:deployment, tenant: tenant, status: :pending)

      {:ok, release} =
        Releases.plan_release(app, [
          %{type: :dependency_container, resource_handle: %{"deployment_id" => companion.id}},
          %{type: :app_container}
        ])

      view = open(conn, companion, "releases")

      assert has_element?(view, "#releases-current #release-#{release.id}")
      refute has_element?(view, "#releases-empty")
    end
  end
end
