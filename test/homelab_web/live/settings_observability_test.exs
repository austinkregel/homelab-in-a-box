defmodule HomelabWeb.SettingsObservabilityTest do
  @moduledoc "Settings › Observability, in each state HIAB and the stack can be in."
  use HomelabWeb.ConnCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Deployments.Release
  alias Homelab.Mocks.DockerClient
  alias Homelab.Observability.{Exporter, StackExport, Stacks}
  alias Homelab.{Repo, StackDaemon}
  alias Homelab.Test.StubOtlpExporter
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, []} end)
    StackDaemon.start()
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=observability")
    _ = render_async(view)
    assert DaisyClasses.find(render(view)) == []
    view
  end

  defp toggle(view, enabled),
    do: view |> form("#settings-form", observability: %{enabled: enabled}) |> render_change()

  defp save(view), do: view |> element("#settings-form") |> render_submit(saved(view))

  # What the browser submits: the switch as it stands.
  defp saved(view) do
    on? = has_element?(view, "#observability-enabled[checked]")
    %{"observability" => %{"enabled" => to_string(on?)}}
  end

  defp release_running! do
    d = insert(:deployment)

    Repo.insert!(%Release{
      status: hd(Release.active_statuses()),
      tenant_id: d.tenant_id,
      app_template_id: d.app_template_id,
      deployment_id: d.id
    })
  end

  # HIAB's exporter for `signal` has sent one batch to `url`, with `outcome`.
  defp exported(signal, url, outcome) do
    outcomes = start_supervised!({Agent, fn -> [outcome] end}, id: {signal, url})

    {:ok, state} =
      Exporter.init(%{
        signal: signal,
        url: url,
        inner: StubOtlpExporter,
        outcomes: outcomes,
        test_pid: self()
      })

    Exporter.export([1], :resource, state)
    on_exit(fn -> Exporter.reset_status(signal, url) end)
  end

  describe "without a stack" do
    test "offers to install one, and has nothing to save", %{conn: conn} do
      view = open(conn)

      assert has_element?(view, "#settings-nav a, #settings-nav button", "Observability")
      assert has_element?(view, "#observability-empty")

      assert has_element?(
               view,
               "#observability-install[href='/catalog?install=observability']"
             )

      refute has_element?(view, "#observability-delivery-list")
      refute has_element?(view, "#observability-unlink")
      refute has_element?(view, "#settings-form")
      refute has_element?(view, "#observability-restart")
    end

    test "a stack whose apps have all been deleted counts as none", %{conn: conn} do
      for m <- StackDaemon.stack!().members, do: Repo.delete!(m.deployment)
      assert has_element?(open(conn), "#observability-empty")
    end

    test "shows what is sent where the environment says", %{conn: conn} do
      url = "http://elsewhere.test/v1/metrics"
      System.put_env("OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", url)
      on_exit(fn -> System.delete_env("OTEL_EXPORTER_OTLP_METRICS_ENDPOINT") end)
      StackDaemon.sending(%{traces: nil, metrics: url, logs: nil})

      view = open(conn)
      assert has_element?(view, "#observability-env")
      assert has_element?(view, "#observability-metrics", url)
      assert has_element?(view, "#observability-traces", "Not sent")
      refute has_element?(view, "#observability-app-logs")
    end
  end

  describe "a stack HIAB does not send to yet" do
    setup do: %{stack: StackDaemon.stack!()}

    test "is said to wait for a restart, which the button does", %{conn: conn} do
      view = open(conn)
      assert has_element?(view, "#observability-restart", "after a restart")
      assert has_element?(view, "#observability-config-rules", "Left out until HIAB sends")

      view |> element("#observability-restart-button") |> render_click()
      path = StackDaemon.restart_path()
      assert_receive {:posted, ^path}, 5_000
      assert has_element?(view, "#observability-restart-button[disabled]", "Restarting…")
    end

    test "cannot be restarted while work is running, and says which", %{conn: conn} do
      release_running!()
      view = open(conn)

      assert has_element?(view, "#observability-restart-button[disabled]")
      assert has_element?(view, "#observability-restart-busy", "1 deployment")
      assert has_element?(view, "#observability-unlink[disabled]")
    end

    test "work that started since the page was drawn refuses the restart too", %{conn: conn} do
      view = open(conn)
      release_running!()

      view |> element("#observability-restart-button") |> render_click()
      assert render_async(view) =~ "HIAB cannot restart while work is running: 1 deployment."
      assert has_element?(view, "#observability-restart-button", "Restart HIAB")
      refute_received {:posted, _}
    end

    test "says what the daemon refused the restart with", %{conn: conn} do
      view = open(conn)
      stub(DockerClient, :post, fn _, _, _ -> {:error, {:http_error, 500, "no"}} end)

      view |> element("#observability-restart-button") |> render_click()
      assert render_async(view) =~ "HIAB could not be restarted"
      refute has_element?(view, "#observability-restart-button[disabled]")
    end

    test "says why HIAB could not start sending", %{conn: conn} do
      StackDaemon.put_env(StackExport, failure: "the network is gone.")
      assert has_element?(open(conn), "#observability-restart", "the network is gone.")
    end

    test "outside a container, says HIAB cannot reach it and offers no restart", %{conn: conn} do
      StackDaemon.in_container(false)
      view = open(conn)

      assert has_element?(view, "#observability-restart", "does not run in a container")
      refute has_element?(view, "#observability-restart-button")
    end

    test "lists its apps and where Grafana is", %{conn: conn, stack: stack} do
      view = open(conn)

      for m <- stack.members do
        assert has_element?(
                 view,
                 "#observability-member-#{m.role} a[href='/deployments/#{m.deployment_id}']",
                 m.deployment.app_template.name
               )
      end

      assert has_element?(view, "#observability-grafana[href='https://grafana.example.test']")
      assert has_element?(view, "#observability-members-heading", "10 apps in Observability")
    end
  end

  describe "a stack HIAB sends to" do
    setup do
      stack = StackDaemon.stack!()
      sent = Stacks.endpoints(stack)
      StackDaemon.sending(sent)
      %{stack: stack, sent: sent}
    end

    test "has no restart to wait for", %{conn: conn} do
      view = open(conn)
      refute has_element?(view, "#observability-restart")
      assert has_element?(view, "#observability-traces", "None sent since HIAB started")
      assert has_element?(view, "#observability-traces", "VictoriaTraces")
    end

    test "shows each signal as it was last sent, and why one fails", %{conn: conn, sent: sent} do
      Req.Test.stub(StackDaemon, &Plug.Conn.resp(&1, 503, "busy"))
      exported(:traces, sent.traces, :ok)
      exported(:logs, sent.logs, {:error, :econnrefused})

      view = open(conn)
      assert has_element?(view, "#observability-traces [aria-label='Sending']")
      assert has_element?(view, "#observability-traces", "Last sent")
      assert has_element?(view, "#observability-logs [aria-label='Failing']")
      assert has_element?(view, "#observability-logs", "Failing since")
      assert has_element?(view, "#observability-logs", "VictoriaLogs answered 503")
    end

    test "off its network, says so instead of asking it", %{conn: conn, sent: sent} do
      StackDaemon.on_network(false)
      Req.Test.stub(StackDaemon, fn _ -> raise "asked the stack" end)
      exported(:logs, sent.logs, {:error, :nxdomain})

      view = open(conn)

      for id <- ~w(logs app-logs container-metrics),
          do:
            assert(
              has_element?(view, "#observability-#{id}", "HIAB is not on the stack's network")
            )

      assert has_element?(view, "#observability-app-logs [aria-label='Unknown']")
    end

    test "shows what arrives from the apps, and reads it again while open", %{conn: conn} do
      view = open(conn)
      assert has_element?(view, "#observability-app-logs", "0 of 0 apps")
      assert has_element?(view, "#observability-container-metrics", "No sample in the last hour")

      now = System.system_time(:second)

      Req.Test.stub(
        StackDaemon,
        &Plug.Conn.resp(&1, 200, ~s({"data":{"result":[{"value":[1,"#{now}"]}]}}))
      )

      send(view.pid, :refresh_observability)
      _ = render_async(view)
      assert has_element?(view, "#observability-container-metrics", "Newest sample")
      assert has_element?(view, "#observability-container-metrics [aria-label='Arriving']")
    end

    test "reads nothing more once another section is open", %{conn: conn} do
      view = open(conn)
      render_click(view, "switch_section", %{"section" => "users"})
      Req.Test.stub(StackDaemon, fn _ -> raise "asked the stack" end)

      send(view.pid, :refresh_observability)
      refute has_element?(view, "#observability-section")
      refute render_async(view) =~ "could not be read"
    end

    test "says when its apps have changed since HIAB started", %{conn: conn, sent: sent} do
      StackDaemon.sending(%{sent | logs: "http://homelab_old_victoria-logs:9428/insert"})
      view = open(conn)
      assert has_element?(view, "#observability-restart", "apps have changed")
    end

    test "configuration of another version of HIAB is out of date", %{conn: conn, stack: stack} do
      assert :ok = Stacks.refresh_config()
      assert has_element?(open(conn), "#observability-config-dashboards", "Written")

      grafana = Enum.find(stack.members, &(&1.role == :dashboards))
      Repo.update!(Ecto.Changeset.change(grafana, config_digest: "older"))

      assert has_element?(open(conn), "#observability-config-dashboards", "Out of date")
    end
  end

  describe "the switch" do
    setup do
      stack = StackDaemon.stack!()
      StackDaemon.sending(Stacks.endpoints(stack))
      %{stack: stack}
    end

    test "turned off, warns of the restart, and saving disables the stack and restarts",
         %{conn: conn} do
      view = open(conn)
      refute has_element?(view, "#settings-restarts-hiab")

      toggle(view, "false")
      assert has_element?(view, "#settings-restarts-hiab")
      assert has_element?(view, "#settings-savebar", "Send to the stack")

      save(view)
      refute Stacks.get().enabled
      path = StackDaemon.restart_path()
      assert_receive {:posted, "/networks/homelab_tenant_observability/disconnect"}
      assert_receive {:posted, ^path}, 5_000
      assert has_element?(view, "#observability-restart", "It stops when it restarts")
    end

    test "turned back on before HIAB restarted, goes back to the stack without one",
         %{conn: conn, stack: stack} do
      Repo.update!(Ecto.Changeset.change(stack, enabled: false))
      StackDaemon.on_network(false)
      view = open(conn)

      toggle(view, "true")
      refute has_element?(view, "#settings-restarts-hiab")

      save(view)
      assert Stacks.get().enabled
      assert_received {:posted, "/networks/homelab_tenant_observability/connect"}
      path = StackDaemon.restart_path()
      refute_received {:posted, ^path}
      refute has_element?(view, "#observability-restart")
    end

    test "changes nothing while HIAB cannot restart, and keeps the change", %{conn: conn} do
      view = open(conn)
      release_running!()
      toggle(view, "false")

      assert save(view) =~ "Nothing was changed. HIAB cannot restart while work is running"
      assert Stacks.get().enabled
      assert has_element?(view, "#settings-savebar", "Send to the stack")
    end

    test "outside a container, is saved and says to restart HIAB", %{conn: conn} do
      StackDaemon.in_container(false)
      view = open(conn)

      toggle(view, "false")
      refute has_element?(view, "#settings-restarts-hiab")

      save(view)
      refute Stacks.get().enabled
      assert has_element?(view, "#observability-restart", "when you restart it")
    end

    test "says what did not work, and leaves the restart to the button", %{conn: conn} do
      stub(DockerClient, :upload_archive, fn _, _, _ -> {:error, :enospc} end)
      view = open(conn)
      toggle(view, "false")

      assert save(view) =~ "not all of it worked. :enospc"
      refute Stacks.get().enabled
      assert has_element?(view, "#observability-restart-button", "Restart HIAB")
    end

    test "restarts nothing while the environment says where HIAB sends", %{conn: conn} do
      url = "http://elsewhere.test/v1/metrics"
      System.put_env("OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", url)
      on_exit(fn -> System.delete_env("OTEL_EXPORTER_OTLP_METRICS_ENDPOINT") end)
      StackDaemon.sending(%{traces: nil, metrics: url, logs: nil})

      view = open(conn)
      assert has_element?(view, "#observability-env")
      toggle(view, "false")
      refute has_element?(view, "#settings-restarts-hiab")
    end
  end

  describe "unlinking" do
    setup do
      stack = StackDaemon.stack!()
      StackDaemon.sending(Stacks.endpoints(stack))
      %{stack: stack}
    end

    test "is confirmed first, keeps the apps and restarts HIAB", %{conn: conn, stack: stack} do
      view = open(conn)

      view |> element("#observability-unlink") |> render_click()
      assert has_element?(view, "#unlink-stack-dialog", "10 apps and their data stay")
      view |> element("#unlink-stack-cancel") |> render_click()
      refute has_element?(view, "#unlink-stack-dialog")
      assert Stacks.get()

      view |> element("#observability-unlink") |> render_click()
      view |> element("#unlink-stack-confirm") |> render_click()

      path = StackDaemon.restart_path()
      assert_receive {:posted, ^path}, 5_000
      assert Stacks.get() == nil
      for m <- stack.members, do: assert(Repo.reload(m.deployment))
      assert has_element?(view, "#observability-empty")
    end

    test "says HIAB restarts only when it does", %{conn: conn} do
      assert has_element?(open(conn), "#observability-unlink-row", "and restarts")

      StackDaemon.sending(%{traces: nil, metrics: nil, logs: nil})
      view = open(conn)
      refute has_element?(view, "#observability-unlink-row", "restarts")

      view |> element("#observability-unlink") |> render_click()
      view |> element("#unlink-stack-confirm") |> render_click()
      assert Stacks.get() == nil
      path = StackDaemon.restart_path()
      refute_received {:posted, ^path}
    end

    test "that does not work keeps the stack and says why", %{conn: conn} do
      stub(DockerClient, :upload_archive, fn _, _, _ -> {:error, :enospc} end)
      view = open(conn)

      view |> element("#observability-unlink") |> render_click()
      html = view |> element("#unlink-stack-confirm") |> render_click()

      assert html =~ "The stack was not unlinked. :enospc"
      assert Stacks.get()
      path = StackDaemon.restart_path()
      refute_received {:posted, ^path}
    end

    test "is refused when work started since the page was drawn", %{conn: conn} do
      view = open(conn)
      view |> element("#observability-unlink") |> render_click()
      release_running!()

      assert view |> element("#unlink-stack-confirm") |> render_click() =~ "1 deployment"
      assert Stacks.get().enabled
    end
  end
end
