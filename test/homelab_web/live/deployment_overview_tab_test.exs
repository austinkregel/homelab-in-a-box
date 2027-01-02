defmodule HomelabWeb.DeploymentOverviewTabTest do
  @moduledoc """
  The Overview tab of the deployment page: the header and its actions, the failure
  notices, the readiness checks that still need attention, and the Container, Network
  and Resources cards.

  States that arrive asynchronously (the TLS probe) are rendered through the tab
  component directly, so each one is asserted without racing the probe task.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.BackupTarget
  alias Homelab.Deployments
  alias Homelab.Deployments.Readiness
  alias Homelab.Deployments.Release
  alias Homelab.Deployments.Releases
  alias Homelab.Networking.TlsProbeStub
  alias HomelabWeb.DeploymentLive.OverviewTab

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
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:deploy, fn _spec -> {:ok, "recreated_container"} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    on_exit(fn -> Application.delete_env(:homelab, :tls_probe_result) end)

    tenant = insert(:tenant)

    template =
      insert(:app_template,
        image: "lscr.io/linuxserver/plex:1.42.2",
        exposure_mode: :sso_protected
      )

    deployment =
      insert(:deployment,
        tenant: tenant,
        app_template: template,
        status: :running,
        external_id: "container_overview",
        domain: "plex.example.test",
        routed_port: 32_400
      )

    {:ok, tenant: tenant, template: template, deployment: deployment}
  end

  defp open(conn, deployment) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=overview")
    view
  end

  # The tab as the page renders it, with `overrides` replacing any assign.
  defp render_tab(deployment, overrides) do
    deployment = Deployments.get_deployment!(deployment.id)

    assigns =
      Map.merge(
        %{
          admin?: true,
          deployment: deployment,
          driving_release: Releases.driving_release(deployment.id),
          step_subjects: %{},
          tls: :no_domain,
          readiness: Readiness.checks(deployment),
          resource_stats: nil
        },
        Map.new(overrides)
      )

    render_component(&OverviewTab.tab/1, assigns) |> LazyHTML.from_fragment()
  end

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  defp text(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  describe "header" do
    test "a running, routed deployment offers Open and Restart, and the rest in its menu",
         %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      assert has_element?(view, "#overview-header h1", "Overview")
      assert has_element?(view, "#overview-header", "lscr.io/linuxserver/plex:1.42.2")

      assert has_element?(
               view,
               ~s(#deployment-actions a#open-deployment[href="https://plex.example.test"])
             )

      assert has_element?(view, "#deployment-actions #restart-deployment")
      refute has_element?(view, "#start-deployment")

      assert has_element?(view, "#deployment-menu-menu #stop-deployment")
      assert has_element?(view, "#deployment-menu-menu #overview-redeploy", "Re-run deploy")
      assert has_element?(view, "#deployment-menu-menu #recheck-tls")
      assert has_element?(view, "#deployment-menu-menu #delete-deployment[data-danger]")
    end

    test "Delete is the last item in the menu", %{deployment: dep} do
      doc = render_tab(dep, tls: :loading)

      ids = doc |> LazyHTML.query("#deployment-menu-menu button") |> LazyHTML.attribute("id")

      assert List.last(ids) == "delete-deployment"
    end

    test "a deployment with no domain has no Open and no certificate action", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      dep =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "container_no_domain",
          domain: nil
        )

      view = open(conn, dep)

      refute has_element?(view, "#open-deployment")
      refute has_element?(view, "#recheck-tls")
    end

    test "a host-port deployment has no Open, even with a domain", %{
      conn: conn,
      tenant: tenant
    } do
      template = insert(:app_template, exposure_mode: :host)

      dep =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "container_host"
        )

      view = open(conn, dep)

      refute has_element?(view, "#open-deployment")
    end

    test "a stopped deployment offers Start instead of Restart and Stop", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      dep =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :stopped,
          external_id: nil
        )

      view = open(conn, dep)

      assert has_element?(view, "#deployment-actions #start-deployment")
      refute has_element?(view, "#restart-deployment")
      refute has_element?(view, "#stop-deployment")
    end

    test "Restart restarts the container", %{conn: conn, deployment: dep} do
      expect(Homelab.Mocks.Orchestrator, :restart, fn "container_overview" -> :ok end)

      view = open(conn, dep)
      view |> element("#restart-deployment") |> render_click()
      render_async(view)

      assert Deployments.get_deployment!(dep.id).status == :deploying
    end

    test "Stop in the menu stops the deployment", %{conn: conn, deployment: dep} do
      view = open(conn, dep)
      view |> element("#stop-deployment") |> render_click()
      render_async(view)

      assert Deployments.get_deployment!(dep.id).status == :stopped
      assert has_element?(view, "#start-deployment")
    end

    test "Re-run deploy plans a release, and then reports its progress", %{
      conn: conn,
      deployment: dep
    } do
      assert Releases.driving_release(dep.id) == nil

      view = open(conn, dep)
      view |> element("#overview-redeploy") |> render_click()

      release = Releases.driving_release(dep.id)
      assert %Release{} = release
      refute Release.terminal?(release)

      assert has_element?(view, "#overview-redeploy[disabled]")
      refute has_element?(view, "#overview-redeploy", "Re-run deploy")
      assert has_element?(view, "#overview-release-progress")
      assert has_element?(view, "#overview-header", "Release ##{release.id}")
    end

    test "Delete removes the deployment and leaves the page", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      assert {:error, {:live_redirect, %{to: "/"}}} =
               view |> element("#delete-deployment") |> render_click()

      assert_raise Ecto.NoResultsError, fn -> Deployments.get_deployment!(dep.id) end
    end

    test "Delete keeps the app and says why when the DNS provider refuses", context do
      %{conn: conn, deployment: dep} = context

      insert(:dns_record,
        dns_zone: insert(:dns_zone, name: "example.test"),
        deployment: dep,
        name: "plex",
        scope: :internal,
        provider_record_id: "rec_plex"
      )

      expect(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, "rec_plex" ->
        {:error, {:api_error, 403, "read only"}}
      end)

      view = open(conn, dep)
      view |> element("#delete-deployment") |> render_click()

      assert has_element?(
               view,
               "#flash-error",
               "plex.example.test: Mock DNS answered 403: read only"
             )

      assert Deployments.get_deployment!(dep.id).status == :running
    end

    test "Check certificate again probes the domain again", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      html = view |> element("#recheck-tls") |> render_click()

      assert html
             |> LazyHTML.from_fragment()
             |> text("#overview-certificate")
             |> String.contains?("Checking…")
    end
  end

  describe "failure notices" do
    test "a failed deployment shows its error", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      dep =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :failed,
          error_message: "container exited 1",
          domain: nil
        )

      view = open(conn, dep)

      assert has_element?(view, "#deployment-error[role=alert]", "container exited 1")
    end

    test "a release stopped at a failed step names the step and its reason", %{
      conn: conn,
      deployment: dep
    } do
      {:ok, release} = Releases.plan_release(dep, [%{type: :app_container}])
      [step] = release.steps
      {:ok, _} = Releases.transition_step(step, :failed, [:pending], reason: {"error", "boom"})
      {:ok, _} = Releases.transition_release(release, :failed, Release.active_statuses())

      view = open(conn, dep)

      assert has_element?(view, "#release-failure", "Container created")
      assert has_element?(view, "#release-failure", "boom")
      refute has_element?(view, "#overview-redeploy[disabled]")
    end

    test "an app taken off Traefik for want of its access check says so", %{
      conn: conn,
      deployment: dep
    } do
      dep |> Ecto.Changeset.change(unguarded_at: DateTime.utc_now()) |> Homelab.Repo.update!()

      view = open(conn, dep)

      assert has_element?(view, "#deployment-unguarded[role=alert]", "Deploy the app again")
      refute has_element?(view, "#production-ready")
    end

    test "an app whose address another app's container keeps closed says which", %{
      conn: conn,
      deployment: dep
    } do
      wiki =
        insert(:deployment,
          tenant: insert(:tenant, name: "Home"),
          app_template: insert(:app_template, name: "Wiki")
        )

      dep |> Ecto.Changeset.change(closed_by_id: wiki.id) |> Homelab.Repo.update!()
      view = open(conn, dep)

      assert has_element?(view, "#deployment-address-closed[role=alert]", "Wiki in Home")
      refute has_element?(view, "#production-ready")
    end

    test "a running deployment shows no notice", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      refute has_element?(view, "#deployment-address-closed")
      refute has_element?(view, "#deployment-unguarded")
      refute has_element?(view, "#deployment-error")
      refute has_element?(view, "#release-failure")
    end
  end

  describe "production readiness" do
    setup do: BackupTarget.confirm_recovery_key()

    test "lists only the checks that are not ready, with the count in the heading", %{
      conn: conn,
      deployment: dep
    } do
      checks = Readiness.checks(dep)
      gaps = Enum.filter(checks, &(&1.status == :gap))
      assert [_ | _] = gaps

      view = open(conn, dep)

      assert has_element?(
               view,
               "#readiness-count",
               "#{length(checks) - length(gaps)} of #{length(checks)} ready"
             )

      for check <- checks do
        assert has_element?(view, "#readiness-checklist #readiness-#{check.key}") ==
                 (check.status == :gap)
      end

      refute has_element?(view, "#production-ready")
    end

    test "a check's menu item opens the tab that fixes it", %{conn: conn, deployment: dep} do
      gap = Enum.find(Readiness.checks(dep), &(&1.status == :gap))
      view = open(conn, dep)

      assert has_element?(view, "#readiness-#{gap.key}-menu #readiness-fix-#{gap.key}")
      view |> element("#readiness-fix-#{gap.key}") |> render_click()

      assert_patched(view, ~p"/deployments/#{dep.id}?tab=#{gap.fix_tab}")
    end

    test "when every check passes the section is gone and the header says ready", %{
      conn: conn,
      deployment: dep
    } do
      insert(:backup_job, deployment: dep, status: :completed, manifest: backup_manifest(dep))
      assert Readiness.ready?(Deployments.get_deployment!(dep.id))

      view = open(conn, dep)

      refute has_element?(view, "#readiness")
      assert has_element?(view, "#overview-header #production-ready", "Production ready")
    end
  end

  describe "container card" do
    test "shows the image, state, restart policy, memory limit, id and creation date", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep)

      assert has_element?(view, "#overview-image", "lscr.io/linuxserver/plex:1.42.2")
      refute has_element?(view, "#overview-image .hl-tag", "Pinned")
      assert has_element?(view, "#overview-state .hl-ink-success", "Running")
      assert has_element?(view, "#overview-restart-policy", "unless-stopped")
      assert has_element?(view, "#overview-memory-limit", "256.0 MB")
      assert has_element?(view, "#overview-container-id", "container_overview")

      assert has_element?(
               view,
               "#overview-created",
               Calendar.strftime(dep.inserted_at, "%b %-d, %Y")
             )
    end

    test "a pinned image is marked as pinned", %{conn: conn, deployment: dep} do
      {:ok, pinned} = Deployments.update_deployment(dep, %{image_override: "plex:1.41.0"})

      view = open(conn, pinned)

      assert has_element?(view, "#overview-image", "plex:1.41.0")
      assert has_element?(view, "#overview-image .hl-tag", "Pinned")
    end

    test "no memory limit is said as such", %{conn: conn, tenant: tenant} do
      template = insert(:app_template, resource_limits: %{})

      dep =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "container_unlimited"
        )

      view = open(conn, dep)

      assert has_element?(view, "#overview-memory-limit", "No limit")
    end

    test "Change on the image opens Settings", %{conn: conn, deployment: dep} do
      view = open(conn, dep)
      view |> element("#overview-change-image") |> render_click()

      assert_patched(view, ~p"/deployments/#{dep.id}?tab=settings")
    end
  end

  describe "network card" do
    test "shows the access mode, route and authentication", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      assert has_element?(view, "#overview-network .hl-kv-aside", "Reverse proxy")
      assert has_element?(view, "#overview-route", "plex.example.test")
      assert has_element?(view, "#overview-route", "32400")
      assert has_element?(view, "#overview-auth", "SSO")
    end

    test "a host-port deployment has no authentication row", %{conn: conn, tenant: tenant} do
      template = insert(:app_template, exposure_mode: :host)

      dep =
        insert(:deployment,
          tenant: tenant,
          app_template: template,
          status: :running,
          external_id: "container_host_ports",
          domain: nil
        )

      view = open(conn, dep)

      assert has_element?(view, "#overview-network .hl-kv-aside", "Host ports")
      refute has_element?(view, "#overview-route")
      refute has_element?(view, "#overview-auth")
      refute has_element?(view, "#overview-certificate")
    end

    test "while the certificate is being probed it says so", %{deployment: dep} do
      for tls <- [:idle, :loading] do
        doc = render_tab(dep, tls: tls)

        assert text(doc, "#overview-certificate .hl-ink-subtle") == "Checking…"
        assert count(doc, "#overview-issuer") == 0
        assert count(doc, "#tls-problem") == 0
      end
    end

    test "a valid certificate shows its expiry and issuer, and no notice", %{deployment: dep} do
      cert = TlsProbeStub.healthy("plex.example.test")
      doc = render_tab(dep, tls: {:ok, cert})

      assert text(doc, "#overview-certificate .hl-ink-success") =~ "Valid until"
      assert text(doc, "#overview-certificate") =~ "(60d)"
      assert text(doc, "#overview-issuer .hl-kv-value") == "Let's Encrypt R3"
      assert count(doc, "#tls-problem") == 0
    end

    test "an expiring certificate is a warning", %{deployment: dep} do
      cert = %{TlsProbeStub.healthy("plex.example.test") | status: :expiring, days_remaining: 9}
      doc = render_tab(dep, tls: {:ok, cert})

      assert text(doc, "#overview-certificate .hl-ink-warning") =~ "Expires"
      assert text(doc, "#overview-certificate") =~ "(9d)"
      assert count(doc, "#tls-problem") == 0
    end

    test "a self-signed certificate is an error with what it means", %{deployment: dep} do
      doc = render_tab(dep, tls: {:ok, TlsProbeStub.self_signed()})

      assert text(doc, "#overview-certificate .hl-ink-error") == "Self-signed"
      assert text(doc, "#overview-issuer .hl-kv-value") == "TRAEFIK DEFAULT CERT"
      assert text(doc, "#tls-problem") =~ "ACME never issued a real one"
    end

    test "a certificate for another name says which name it is for", %{deployment: dep} do
      cert = %{
        TlsProbeStub.healthy("other.example.test")
        | status: :name_mismatch,
          subject: "other.example.test"
      }

      doc = render_tab(dep, tls: {:ok, cert})

      assert text(doc, "#overview-certificate .hl-ink-error") == "Wrong name"
      assert text(doc, "#tls-problem") =~ "other.example.test, not this domain"
    end

    test "an expired certificate is an error", %{deployment: dep} do
      cert = %{TlsProbeStub.healthy("plex.example.test") | status: :expired, days_remaining: 0}
      doc = render_tab(dep, tls: {:ok, cert})

      assert text(doc, "#overview-certificate .hl-ink-error") =~ "Expired"
      assert text(doc, "#tls-problem") =~ "Browsers are rejecting this certificate"
    end

    test "a failed handshake is an error with the reason", %{deployment: dep} do
      doc = render_tab(dep, tls: {:error, {:handshake_failed, :econnrefused}})

      assert text(doc, "#overview-certificate .hl-ink-error") == "No TLS handshake"
      assert count(doc, "#overview-issuer") == 0
      assert text(doc, "#tls-problem") =~ "Could not complete a TLS handshake"
      assert text(doc, "#tls-problem") =~ "econnrefused"
    end
  end

  describe "resources card" do
    test "is absent when the orchestrator reports no stats", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      refute has_element?(view, "#resource-usage")
    end

    test "shows the current CPU and memory in use against the limit", %{
      conn: conn,
      deployment: dep
    } do
      stub(Homelab.Mocks.Orchestrator, :stats, fn _id ->
        {:ok, %{cpu_percent: 12.04, memory_usage: 1_048_576, memory_limit: 4_194_304}}
      end)

      view = open(conn, dep)

      assert has_element?(view, "#resource-cpu", "12.0%")
      assert has_element?(view, "#resource-memory", "1.0 MB of 4.0 MB")
    end

    test "a zero memory limit is left out", %{deployment: dep} do
      stats = %{cpu_percent: 0, memory_usage: 2048, memory_limit: 0}
      doc = render_tab(dep, resource_stats: stats)

      assert text(doc, "#resource-cpu .hl-kv-value") == "0.0%"
      assert text(doc, "#resource-memory .hl-kv-value") == "2.0 KB"
    end
  end
end
