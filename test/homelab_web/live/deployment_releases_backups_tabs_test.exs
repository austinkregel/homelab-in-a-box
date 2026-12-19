defmodule HomelabWeb.DeploymentReleasesBackupsTabsTest do
  @moduledoc """
  What the Releases and Backups tabs of the deployment page show for each state their
  data can be in: nothing yet, in progress, succeeded, failed, and with history.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Backups
  alias Homelab.Backups.Failure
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

    tenant = insert(:tenant)
    template = insert(:app_template)

    deployment =
      insert(:deployment,
        tenant: tenant,
        app_template: template,
        status: :running,
        external_id: "container_rb"
      )

    {:ok, tenant: tenant, template: template, deployment: deployment}
  end

  defp open(conn, deployment, tab) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=#{tab}")
    view
  end

  defp finish(release, status, opts \\ []) do
    {:ok, release} =
      Releases.transition_release(release, status, [:planning, :provisioning], opts)

    release
  end

  describe "releases tab with no releases" do
    test "shows the header with Re-run deploy and an empty state", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "releases")

      assert has_element?(view, "#releases-header h1", "Releases")
      assert has_element?(view, "#releases-header #releases-redeploy", "Re-run deploy")
      assert has_element?(view, "#releases-empty", "No releases yet")
      refute has_element?(view, "#releases-current")
      refute has_element?(view, "#releases-history")
      refute has_element?(view, "#releases-header .hl-header-facts")
    end
  end

  describe "releases tab with a release in progress" do
    test "the release is a row with its steps open beneath it", %{conn: conn, deployment: dep} do
      {:ok, release} =
        Releases.plan_release(dep, [
          %{stage: :workload, type: :app_container},
          %{stage: :workload, type: :await_health},
          %{stage: :naming, type: :publish_dns}
        ])

      [container, health, dns] = Enum.sort_by(release.steps, & &1.position)
      {:ok, _} = Releases.transition_step(container, :completed, [:pending])
      {:ok, _} = Releases.transition_step(health, :running, [:pending])

      view = open(conn, dep, "releases")
      row = "#releases-current #release-#{release.id} #release-#{release.id}-row"

      assert has_element?(view, "#releases-current h2", "In progress")
      assert has_element?(view, "#{row} .hl-item-status.hl-ink-info[aria-label='Planning']")
      assert has_element?(view, "#{row} .hl-item-id", "##{release.id}")
      assert has_element?(view, "#{row} .hl-item-title", "Deploy")
      assert has_element?(view, "#{row} .hl-item-sub", "3 steps")
      assert has_element?(view, "#{row} #release-#{release.id}-menu")

      assert has_element?(view, "#releases-header .hl-header-facts", "Planning ##{release.id}")

      steps = "#release-#{release.id}-steps"
      refute has_element?(view, "#{steps}.hidden")
      assert has_element?(view, "#{steps} p.hl-caps", "Workload")
      assert has_element?(view, "#{steps} p.hl-caps", "Naming")

      assert has_element?(
               view,
               "#{steps} #release-step-#{container.id}.hl-step-done",
               "Completed"
             )

      assert has_element?(view, "#{steps} #release-step-#{health.id}.hl-step-running .hl-spin")
      assert has_element?(view, "#{steps} #release-step-#{dns.id}.hl-step-pending", "Pending")

      assert has_element?(view, "#releases-redeploy[disabled]")
    end

    test "a skipped step says why on its own line", %{conn: conn, deployment: dep} do
      {:ok, release} = Releases.plan_release(dep, [%{stage: :naming, type: :publish_dns}])
      [dns] = release.steps

      {:ok, _} =
        Releases.transition_step(dns, :skipped, [:pending],
          reason: {"skipped", "it holds no domain to resolve"}
        )

      view = open(conn, dep, "releases")

      assert has_element?(
               view,
               "#release-step-#{dns.id}.hl-step-skipped p.hl-step-note",
               "it holds no domain to resolve"
             )

      refute has_element?(view, "#release-step-#{dns.id} p.hl-ink-error")
      refute has_element?(view, "#release-step-#{dns.id} p.hl-ink-warning")
    end
  end

  describe "releases tab with finished releases" do
    test "a succeeded release is what is running now", %{conn: conn, deployment: dep} do
      {:ok, release} =
        Releases.plan_release(dep, [%{type: :app_container}], plan: %{"kind" => "reconfigure"})

      release = finish(release, :running)

      view = open(conn, dep, "releases")
      row = "#release-#{release.id}-row"

      assert has_element?(view, "#releases-current h2", "Running now")
      assert has_element?(view, "#{row} .hl-item-status.hl-ink-success[aria-label='Succeeded']")
      assert has_element?(view, "#{row} .hl-item-title", "Config change")

      assert has_element?(
               view,
               "#releases-header .hl-header-facts",
               "Running ##{release.id} since"
             )

      refute has_element?(view, "#releases-redeploy[disabled]")
    end

    test "a failed release says why on its row", %{conn: conn, deployment: dep} do
      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
      release = finish(release, :failed, error: "Container unhealthy after 120 s")

      view = open(conn, dep, "releases")
      row = "#release-#{release.id}-row"

      assert has_element?(view, "#releases-current h2", "Latest")
      assert has_element?(view, "#{row} .hl-item-status.hl-ink-error[aria-label='Failed']")
      assert has_element?(view, "#{row} .hl-item-sub", "Container unhealthy after 120 s")
      assert has_element?(view, "#releases-header .hl-header-facts", "Failed ##{release.id}")
    end

    test "earlier releases are history rows whose steps open from the menu", %{
      conn: conn,
      deployment: dep
    } do
      {:ok, older} = Releases.plan_release(dep, [%{type: :app_container}])
      older = finish(older, :running)

      {:ok, newer} =
        Releases.plan_release(dep, [%{type: :adopt_container}], plan: %{"kind" => "adoption"})

      view = open(conn, dep, "releases")

      assert has_element?(view, "#releases-current #release-#{newer.id}")
      refute has_element?(view, "#releases-current #release-#{older.id}")
      assert has_element?(view, "#release-#{newer.id}-row .hl-item-title", "Adoption")

      assert has_element?(view, "#releases-history #release-#{older.id}-row")
      assert has_element?(view, "#release-#{older.id}-steps.hidden")
      [step] = older.steps
      assert has_element?(view, "#release-#{older.id}-steps #release-step-#{step.id}")

      assert has_element?(
               view,
               "#release-#{older.id}-menu-menu[role=menu] #release-#{older.id}-toggle-steps",
               "Steps"
             )
    end
  end

  describe "releases tab for an app another app's release deploys" do
    setup %{tenant: tenant} do
      donor =
        insert(:deployment,
          tenant: tenant,
          app_template: insert(:app_template, name: "Gluetun", slug: "gluetun"),
          status: :running
        )

      {:ok, donor: donor}
    end

    defp plan_stack(donor, member) do
      {:ok, release} =
        Releases.plan_release(donor, [
          %{stage: :workload, type: :app_container},
          %{
            stage: :namespace,
            type: :netns_child_container,
            resource_handle: %{"deployment_id" => member.id}
          },
          %{
            stage: :namespace,
            type: :await_health,
            resource_handle: %{"deployment_id" => member.id}
          }
        ])

      release
    end

    test "with no releases of its own, that release is the current one", %{
      conn: conn,
      deployment: dep,
      donor: donor
    } do
      release = plan_stack(donor, dep)
      view = open(conn, dep, "releases")

      assert has_element?(view, "#releases-current h2", "In progress")
      assert has_element?(view, "#releases-current #release-#{release.id}-row")
      refute has_element?(view, "#releases-empty")
    end

    test "a newer one is current, above the app's own releases", %{
      conn: conn,
      deployment: dep,
      donor: donor
    } do
      {:ok, own} = Releases.plan_release(dep, [%{type: :app_container}])
      own = finish(own, :running)
      stack = plan_stack(donor, dep)

      view = open(conn, dep, "releases")

      assert has_element?(view, "#releases-header .hl-header-facts", "Planning ##{stack.id}")
      assert has_element?(view, "#releases-current h2", "In progress")
      assert has_element?(view, "#releases-current #release-#{stack.id}-row")

      for step <- stack.steps,
          do: assert(has_element?(view, "#releases-current #release-step-#{step.id}"))

      refute has_element?(view, "#releases-current #release-#{own.id}")
      assert has_element?(view, "#releases-history #release-#{own.id}-row")
    end

    test "its row names the app that ran it and links there, and the app's own does not", %{
      conn: conn,
      deployment: dep,
      donor: donor
    } do
      {:ok, own} = Releases.plan_release(dep, [%{type: :app_container}])
      own = finish(own, :running)
      stack = plan_stack(donor, dep)

      view = open(conn, dep, "releases")
      path = "/deployments/#{donor.id}?tab=releases"

      assert has_element?(
               view,
               "#release-#{stack.id}-row .hl-item-sub a[href='#{path}']",
               "Gluetun"
             )

      assert has_element?(view, "#release-#{stack.id}-row .hl-item-sub", "3 steps")
      refute has_element?(view, "#release-#{own.id}-row .hl-item-sub a")

      donor_view = open(conn, donor, "releases")
      assert has_element?(donor_view, "#release-#{stack.id}-row .hl-item-sub", "3 steps")
      refute has_element?(donor_view, "#release-#{stack.id}-row .hl-item-sub a")
    end

    test "one that starts while the page is open appears and follows its steps", %{
      conn: conn,
      deployment: dep,
      donor: donor
    } do
      {:ok, own} = Releases.plan_release(dep, [%{type: :app_container}])
      own = finish(own, :running)

      view = open(conn, dep, "releases")
      assert has_element?(view, "#releases-current #release-#{own.id}-row")

      stack = plan_stack(donor, dep)
      {:ok, _} = Releases.transition_release(stack, :provisioning, [:planning])

      assert has_element?(view, "#releases-current #release-#{stack.id}-row")
      assert has_element?(view, "#releases-history #release-#{own.id}-row")

      [first | _] = Enum.sort_by(stack.steps, & &1.position)
      {:ok, _} = Releases.transition_step(first, :running, [:pending])

      assert has_element?(view, "#release-step-#{first.id}.hl-step-running")
    end
  end

  describe "backups tab with no backups" do
    test "shows the header with Back up now and an empty state", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "backups")

      assert has_element?(view, "#backups-header h1", "Backups")
      assert has_element?(view, "#backups-header #backup-now[phx-click=trigger_backup]")
      assert has_element?(view, "#backups-empty", "No backups yet")
      refute has_element?(view, "#backups-history")
      refute has_element?(view, "#backups-last")
    end
  end

  describe "backups tab with history" do
    test "each run shows when it started, its result, size and duration", %{
      conn: conn,
      deployment: dep
    } do
      started = ~U[2026-12-15 04:07:00Z]

      completed =
        insert(:backup_job,
          deployment: dep,
          status: :completed,
          manifest: backup_manifest(dep),
          scheduled_at: started,
          started_at: started,
          completed_at: DateTime.add(started, 420),
          size_bytes: 2_147_483_648
        )

      view = open(conn, dep, "backups")
      row = "#backups-table #backup-job-#{completed.id}"

      assert has_element?(view, "#backups-history h2", "History")
      assert has_element?(view, "#backups-history .hl-subtle", "1 run")
      assert has_element?(view, "#{row} td", "Dec 15, 04:07")
      assert has_element?(view, "#{row} .hl-pill.hl-success", "Completed")
      assert has_element?(view, "#{row} td.hl-num", "2.0 GB")
      assert has_element?(view, "#{row} td.hl-num", "7 min")
      assert has_element?(view, "#backups-last", "Last backup Dec 15, 04:14")
      refute has_element?(view, "#backups-empty")
    end

    test "the header says when no run has made a backup that can be restored", %{
      conn: conn,
      deployment: dep
    } do
      insert(:backup_job, deployment: dep, status: :running)
      refute has_element?(open(conn, dep, "backups"), "#backups-never-succeeded")

      # Completed, with no record of which mounts it holds.
      insert(:backup_job, deployment: dep, status: :completed, completed_at: DateTime.utc_now())
      view = open(conn, dep, "backups")
      assert has_element?(view, "#backups-never-succeeded", "Never succeeded")
      refute has_element?(view, "#backups-last")

      insert(:backup_job,
        deployment: dep,
        status: :completed,
        completed_at: DateTime.utc_now(),
        manifest: backup_manifest(dep)
      )

      view = open(conn, dep, "backups")
      refute has_element?(view, "#backups-never-succeeded")
      assert has_element?(view, "#backups-last")
    end

    test "a failed run shows its stored reason on the row", %{conn: conn, deployment: dep} do
      failed =
        insert(:backup_job,
          deployment: dep,
          status: :failed,
          started_at: ~U[2026-12-14 04:07:00Z],
          completed_at: ~U[2026-12-14 04:07:10Z],
          error_message: Failure.to_message(:no_target_configured)
        )

      %{summary: summary, fix: fix} = Failure.describe(:no_target_configured)

      view = open(conn, dep, "backups")
      failure = "#backup-job-#{failed.id} #backup-job-#{failed.id}-failure"

      assert has_element?(view, "#backup-job-#{failed.id} .hl-pill.hl-error", "Failed")
      assert has_element?(view, "#{failure} p.hl-ink-error", summary)
      assert has_element?(view, "#{failure} p.hl-subtle", fix)
      assert has_element?(view, "#backup-job-#{failed.id} td.hl-num", "10 s")
      refute has_element?(view, "#backups-last")
    end

    test "a queued run says when it is due, and an unfinished one has no size or duration", %{
      conn: conn,
      deployment: dep
    } do
      queued =
        insert(:backup_job,
          deployment: dep,
          status: :pending,
          scheduled_at: ~U[2026-12-18 04:00:00Z]
        )

      running =
        insert(:backup_job,
          deployment: dep,
          status: :running,
          scheduled_at: ~U[2026-12-17 04:00:00Z],
          started_at: ~U[2026-12-17 04:00:05Z]
        )

      view = open(conn, dep, "backups")

      assert has_element?(view, "#backup-job-#{queued.id} .hl-pill.hl-warning", "Pending")
      assert has_element?(view, "#backup-job-#{queued.id} p", "Queued for Dec 18, 04:00")
      assert has_element?(view, "#backup-job-#{running.id} .hl-pill.hl-info", "In progress")
      assert has_element?(view, "#backup-job-#{running.id} td", "Dec 17, 04:00")

      for job <- [queued, running] do
        refute has_element?(view, "#backup-job-#{job.id} td.hl-num", ~r/\d/)
        assert has_element?(view, "#backup-job-#{job.id} td.hl-num", "—")
      end

      assert has_element?(view, "#backups-history .hl-subtle", "2 runs")
    end

    test "Back up now queues a run", %{conn: conn, deployment: dep} do
      view = open(conn, dep, "backups")

      view |> element("#backup-now") |> render_click()

      assert [_job] = Backups.list_backup_jobs_for_deployment(dep.id)
    end
  end
end
