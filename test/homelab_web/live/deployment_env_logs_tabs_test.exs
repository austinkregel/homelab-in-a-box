defmodule HomelabWeb.DeploymentEnvLogsTabsTest do
  @moduledoc """
  The Environment and Logs tabs of the deployment page: what each shows in each state
  its module handles, and that every control still sends the event its handler expects.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias HomelabWeb.DeploymentLive.LogsTab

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

    {:ok, tenant: insert(:tenant)}
  end

  defp deployment(tenant, attrs) do
    {default_env, attrs} = Keyword.pop(attrs, :default_env, %{})
    template = insert(:app_template, default_env: default_env)

    insert(
      :deployment,
      Keyword.merge(
        [tenant: tenant, app_template: template, status: :running, external_id: "c1"],
        attrs
      )
    )
  end

  defp open(conn, deployment, tab) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=#{tab}")
    _ = :sys.get_state(view.pid)
    view
  end

  defp texts(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&String.trim(LazyHTML.text(&1)))
  end

  defp attr(view, selector, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
  end

  defp line(text, stream \\ :stdout), do: %Homelab.Docker.LogLine{stream: stream, text: text}

  describe "environment, read" do
    setup %{conn: conn, tenant: tenant} do
      dep =
        deployment(tenant,
          default_env: %{"APP_ENV" => "production", "DB_PASSWORD" => "s3cret"},
          env_vars: env_vars(%{"TZ" => "America/Chicago"})
        )

      %{view: open(conn, dep, "environment")}
    end

    test "the header counts the variables and the secrets among them", %{view: view} do
      assert has_element?(view, "#env-header h1", "Environment")
      assert texts(view, "#env-header .hl-header-facts > span") == ["3 variables", "1 secret"]
      assert has_element?(view, "#env-header #env-edit[phx-click=start_env_edit]")
      refute has_element?(view, "#env-add-var")
    end

    test "the table lists every variable by key, with a secret masked", %{view: view} do
      assert texts(view, "#env-table > tr > td:first-child") == [
               "APP_ENV",
               "DB_PASSWORD",
               "TZ"
             ]

      assert has_element?(view, "#env-table #env-var-APP_ENV td.hl-mono", "production")
      assert has_element?(view, "#env-table #env-var-TZ td.hl-mono", "America/Chicago")

      assert has_element?(
               view,
               "#env-table #env-var-DB_PASSWORD",
               Homelab.SecretKeys.mask()
             )

      refute has_element?(view, "#env-var-DB_PASSWORD", "s3cret")
      refute has_element?(view, "#env-table .hl-more")
      refute has_element?(view, "#env-empty")
    end
  end

  test "an app with no variables shows the empty state instead of a table", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, deployment(tenant, default_env: %{}), "environment")

    assert has_element?(view, "#env-empty")
    refute has_element?(view, "#env-table")
    assert texts(view, "#env-header .hl-header-facts > span") == ["0 variables", "0 secrets"]
    assert has_element?(view, "#env-edit")
  end

  describe "environment, editing" do
    setup %{conn: conn, tenant: tenant} do
      dep =
        deployment(tenant,
          default_env: %{"APP_ENV" => "production"},
          env_vars: env_vars(%{"OPENVPN_PASSWORD" => "hunter2"})
        )

      view = open(conn, dep, "environment")
      view |> element("#env-edit") |> render_click()

      %{view: view, dep: dep}
    end

    test "each row is a key input, a value input and its menu", %{view: view} do
      assert has_element?(view, ~s(#env-rows #env-row-0 input#env-key-0[value="APP_ENV"]))
      assert has_element?(view, ~s(#env-row-0 input#env-value-0[type="text"]))
      assert attr(view, "#env-value-0", "aria-label") == ["APP_ENV value"]

      assert has_element?(view, ~s(#env-row-1 input#env-value-1[type="password"]))

      assert has_element?(
               view,
               ~s(#env-row-1 button[phx-click="toggle_env_visibility"][phx-value-secret="1"])
             )

      assert attr(view, "#env-row-1-menu-button", "aria-label") == [
               "Actions for OPENVPN_PASSWORD"
             ]

      assert has_element?(
               view,
               ~s(#env-row-1-menu-menu #env-remove-1[data-danger][phx-value-id="1"]),
               "Remove OPENVPN_PASSWORD"
             )
    end

    test "the reveal shows a secret's value and hides it again", %{view: view} do
      view |> element(~s(#env-row-1 button[phx-click="toggle_env_visibility"])) |> render_click()
      assert has_element?(view, ~s(#env-value-1[type="text"][value="hunter2"]))

      view |> element(~s(#env-row-1 button[phx-click="toggle_env_visibility"])) |> render_click()
      assert has_element?(view, ~s|#env-value-1[type="password"][placeholder="(unchanged)"]|)
      refute render(view) =~ "hunter2"
    end

    test "with nothing changed there is no save bar, and Cancel leaves the editor", %{
      view: view
    } do
      refute has_element?(view, "#env-savebar")
      assert has_element?(view, "#env-header #env-cancel", "Cancel")

      view |> element("#env-cancel") |> render_click()

      refute has_element?(view, "#env-form")
      assert has_element?(view, "#env-table")
    end

    test "the save bar names each change, and Discard leaves the editor", %{view: view} do
      view
      |> form("#env-form", %{
        "env" => %{
          "0" => %{"key" => "APP_ENV", "value" => "staging"},
          "1" => %{"key" => "OPENVPN_PASSWORD", "value" => ""}
        }
      })
      |> render_change()

      assert has_element?(view, "#env-savebar", "1 unsaved change")
      assert has_element?(view, "#env-savebar", "APP_ENV changed")
      assert has_element?(view, "#env-savebar .hl-pill", "Recreates the container")
      refute has_element?(view, "#env-header #env-cancel")

      view |> element("#env-savebar #env-cancel", "Discard") |> render_click()

      refute has_element?(view, "#env-form")
      assert has_element?(view, "#env-var-APP_ENV", "production")
    end

    test "an added row counts once it has a key", %{view: view} do
      view |> element("#env-add-var") |> render_click()

      assert has_element?(view, ~s(#env-row-2 input#env-key-2[value=""]))
      assert attr(view, "#env-row-2-menu-button", "aria-label") == ["Actions for new variable"]
      refute has_element?(view, "#env-savebar")

      view
      |> form("#env-form", %{"env" => %{"2" => %{"key" => "TZ", "value" => "Etc/UTC"}}})
      |> render_change()

      assert has_element?(view, "#env-savebar", "TZ added")
    end

    test "Remove in a row's menu drops that row, and the others keep theirs", %{view: view} do
      view |> element("#env-remove-1") |> render_click()

      refute has_element?(view, "#env-row-1")
      assert has_element?(view, ~s(#env-key-0[value="APP_ENV"]))
      assert has_element?(view, "#env-savebar", "OPENVPN_PASSWORD removed")
    end

    test "a variable that only the catalog sets has nothing to remove", %{view: view} do
      refute has_element?(view, "#env-row-0-menu")
      assert has_element?(view, "#env-key-0[readonly]")
    end

    test "the save bar's Save submits the rows", %{view: view, dep: dep} do
      view
      |> form("#env-form", %{"env" => %{"0" => %{"key" => "APP_ENV", "value" => "staging"}}})
      |> render_change()

      assert has_element?(view, ~s(#env-savebar #env-save[type="submit"][form="env-form"]))

      view |> form("#env-form") |> render_submit()

      env = env_of(dep)
      assert env["APP_ENV"] == "staging"
      assert env["OPENVPN_PASSWORD"] == "hunter2"
      refute has_element?(view, "#env-form")
    end
  end

  describe "logs" do
    test "shows the lines with stderr labelled, and how many came back", %{
      conn: conn,
      tenant: tenant
    } do
      stub(Homelab.Mocks.Orchestrator, :logs, fn _id, _opts ->
        {:ok, [line("[ls.io-init] done."), line("Critical: libusb_init failed", :stderr)]}
      end)

      view = open(conn, deployment(tenant, []), "logs")

      assert has_element?(view, "#logs-header h1", "Logs")
      assert texts(view, "#logs > .hl-log-head > span") == ["All 2 lines · stdout and stderr"]

      assert texts(view, "#logs-body > .hl-log-line > .hl-log-text") == [
               "[ls.io-init] done.",
               "Critical: libusb_init failed"
             ]

      assert texts(view, ~s(#logs-body > .hl-log-line[data-stream="stderr"] > .hl-log-stream)) ==
               ["err"]

      refute has_element?(view, "#logs-body .hl-log-time")
      refute has_element?(view, "#logs-error")
      refute has_element?(view, "#logs-notice")
    end

    test "a full fetch reads as the last lines, at the size the page asks for", %{
      conn: conn,
      tenant: tenant
    } do
      test_pid = self()

      stub(Homelab.Mocks.Orchestrator, :logs, fn _id, opts ->
        send(test_pid, {:tail, opts[:tail]})
        {:ok, Enum.map(1..opts[:tail], &line("line #{&1}"))}
      end)

      view = open(conn, deployment(tenant, []), "logs")

      assert_received {:tail, tail}
      assert tail == LogsTab.tail_lines()

      assert texts(view, "#logs > .hl-log-head > span") == [
               "Last #{tail} lines · stdout and stderr"
             ]
    end

    test "a container with no output says so", %{conn: conn, tenant: tenant} do
      view = open(conn, deployment(tenant, []), "logs")

      assert texts(view, "#logs > .hl-log-head > span") == ["No output"]
      refute has_element?(view, "#logs-body > .hl-log-line")
    end

    test "Follow is a switch that sends toggle_follow_logs", %{conn: conn, tenant: tenant} do
      view = open(conn, deployment(tenant, []), "logs")

      assert attr(view, "#logs-follow", "aria-checked") == ["false"]

      view |> element("#logs-follow") |> render_click()

      assert attr(view, "#logs-follow", "aria-checked") == ["true"]
    end

    test "a failed fetch keeps the lines and shows the error above them", %{
      conn: conn,
      tenant: tenant
    } do
      stub(Homelab.Mocks.Orchestrator, :logs, fn _id, _opts -> {:ok, [line("kept")]} end)
      view = open(conn, deployment(tenant, []), "logs")

      stub(Homelab.Mocks.Orchestrator, :logs, fn _id, _opts -> {:error, :econnrefused} end)
      view |> element("#logs-refresh") |> render_click()
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#logs-error.hl-notice.hl-error[role=alert]")
      assert has_element?(view, "#logs-error strong", "Failed to load logs")
      assert has_element?(view, "#logs-error details code", "econnrefused")
      assert has_element?(view, "#logs-error", "last successful fetch")
      assert has_element?(view, "#logs-body", "kept")
      assert texts(view, "#logs > .hl-log-head > span") == ["All 1 line · stdout and stderr"]
    end

    test "a failed first fetch says no lines were loaded", %{conn: conn, tenant: tenant} do
      stub(Homelab.Mocks.Orchestrator, :logs, fn _id, _opts -> {:error, :timeout} end)
      view = open(conn, deployment(tenant, []), "logs")

      assert has_element?(view, "#logs-error", "Refresh to try again.")
      assert texts(view, "#logs > .hl-log-head > span") == ["No lines loaded"]
    end

    test "a deployment without a container shows the empty state, with Refresh", %{
      conn: conn,
      tenant: tenant
    } do
      view = open(conn, deployment(tenant, external_id: nil, status: :pending), "logs")

      assert has_element?(view, "#logs-notice.hl-empty strong", "No container")
      assert has_element?(view, "#logs-notice", "waiting for container to start")
      refute has_element?(view, "#logs")

      view |> element("#logs-notice #logs-refresh") |> render_click()
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#logs-notice")
    end

    test "while loading, Refresh is disabled and the head says so" do
      html =
        render_component(&LogsTab.tab/1,
          follow_logs: false,
          logs_loading: true,
          logs_error: nil,
          logs_notice: nil,
          log_lines: []
        )

      doc = LazyHTML.from_fragment(html)

      assert doc |> LazyHTML.query("#logs-refresh[disabled]") |> Enum.count() == 1

      assert doc |> LazyHTML.query("#logs > .hl-log-head > span") |> LazyHTML.text() ==
               "Loading logs…"
    end
  end
end
