defmodule HomelabWeb.DeploymentEnvLogsTabsTest do
  @moduledoc """
  The Environment and Logs tabs of the deployment page: what each shows in each state
  its module handles, and that every control still sends the event its handler expects.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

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

  describe "environment, read" do
    setup %{conn: conn, tenant: tenant} do
      dep =
        deployment(tenant,
          default_env: %{"APP_ENV" => "production", "DB_PASSWORD" => "s3cret"},
          env_overrides: %{"TZ" => "America/Chicago"}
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
          env_overrides: %{"OPENVPN_PASSWORD" => "hunter2"}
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
               ~s(#env-row-1-menu-menu #env-remove-1[data-danger][phx-value-index="1"]),
               "Remove OPENVPN_PASSWORD"
             )
    end

    test "the reveal shows a secret's value and hides it again", %{view: view} do
      view |> element(~s(#env-row-1 button[phx-click="toggle_env_visibility"])) |> render_click()
      assert has_element?(view, ~s(#env-value-1[type="text"][value="hunter2"]))

      view |> element(~s(#env-row-1 button[phx-click="toggle_env_visibility"])) |> render_click()
      assert has_element?(view, ~s(#env-value-1[type="password"]))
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
          "1" => %{"key" => "OPENVPN_PASSWORD", "value" => "hunter2"}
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

    test "Remove in a row's menu drops that row", %{view: view} do
      view |> element("#env-remove-0") |> render_click()

      assert has_element?(view, ~s(#env-key-0[value="OPENVPN_PASSWORD"]))
      refute has_element?(view, "#env-row-1")
      assert has_element?(view, "#env-savebar", "APP_ENV removed")
    end

    test "the save bar's Save submits the rows", %{view: view, dep: dep} do
      view
      |> form("#env-form", %{"env" => %{"0" => %{"key" => "APP_ENV", "value" => "staging"}}})
      |> render_change()

      assert has_element?(view, ~s(#env-savebar #env-save[type="submit"][form="env-form"]))

      view |> form("#env-form") |> render_submit()

      env = Homelab.Deployments.get_deployment!(dep.id).env_overrides
      assert env["APP_ENV"] == "staging"
      assert env["OPENVPN_PASSWORD"] == "hunter2"
      refute has_element?(view, "#env-form")
    end
  end
end
