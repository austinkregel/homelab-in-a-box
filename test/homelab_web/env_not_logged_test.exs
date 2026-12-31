defmodule HomelabWeb.EnvNotLoggedTest do
  @moduledoc """
  With the log at debug level, which also prints what a page or an API client sends, no
  value of a deployment's environment is logged: not while it is typed, saved, shown or
  imported, and not when the page that holds it crashes.
  """
  use HomelabWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  setup :set_mox_global

  @saved "saved-in-the-clear"
  @typed "typed-in-the-clear"

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:error, :not_found} end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:deploy, fn _spec -> {:ok, "container"} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)

    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    tenant = insert(:tenant)

    deployment =
      insert(:deployment,
        tenant: tenant,
        status: :running,
        external_id: "c1",
        env_vars: env_vars(%{"API_KEY" => @saved})
      )

    %{tenant: tenant, deployment: deployment}
  end

  defp refute_values(log) do
    refute log =~ @saved
    refute log =~ @typed
  end

  test "showing a value, typing one and saving it", %{conn: conn, deployment: deployment} do
    log =
      capture_log(fn ->
        {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=environment")
        assert view |> element("#env-show-API_KEY") |> render_click() =~ @saved
        view |> element("#env-edit") |> render_click()

        form = form(view, "#env-form", %{"env" => %{"0" => %{"value" => @typed}}})
        render_change(form)
        render_submit(form)
      end)

    assert env_of(deployment) == %{"API_KEY" => @typed}
    assert log =~ ~s(HANDLE EVENT "save_env")
    assert log =~ ~s("env" => "[FILTERED]")
    refute_values(log)
  end

  test "a request to the API, and one that is refused", ctx do
    path = ~p"/api/v1/spaces/#{ctx.tenant.id}/deployments/#{ctx.deployment.id}"
    conn = put_req_header(ctx.conn, "accept", "application/json")

    log =
      capture_log(fn ->
        assert conn
               |> put(path, %{"deployment" => %{"env" => %{"API_KEY" => @typed}}})
               |> json_response(200)

        assert conn
               |> put(path, %{"deployment" => %{"env" => %{"NO=GOOD" => @typed}}})
               |> json_response(422)

        assert conn
               |> put(path, %{"deployment" => %{"env_overrides" => %{"API_KEY" => @typed}}})
               |> json_response(422)
      end)

    assert env_of(ctx.deployment) == %{"API_KEY" => @typed}
    assert log =~ ~s("env" => "[FILTERED]")
    refute_values(log)
  end

  test "importing a compose file and deploying it", %{conn: conn, tenant: tenant} do
    yaml = """
    services:
      web:
        image: web:1
        environment:
          DB_PASSWORD: #{@saved}
    """

    log =
      capture_log(fn ->
        {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=compose")

        view
        |> form("form[phx-submit=parse_compose]", %{"compose_yaml" => yaml})
        |> render_submit()

        render_change(view, "config_changed", %{
          "env" => %{"0" => %{"key" => "DB_PASSWORD", "value" => @typed}}
        })

        render_click(view, "deploy_compose", %{
          "tenant_id" => to_string(tenant.id),
          "exposure_mode" => "service",
          "domain" => ""
        })
      end)

    assert log =~ ~s("compose_yaml" => "[FILTERED]")
    assert log =~ ~s(HANDLE EVENT "deploy_compose")
    refute_values(log)
  end

  # The page has no clause for the event, so the failed call is given all it holds.
  test "a page that crashes while it shows a value", %{conn: conn, deployment: deployment} do
    Process.flag(:trap_exit, true)
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=environment")
    view |> element("#env-show-API_KEY") |> render_click()
    view |> element("#env-edit") |> render_click()
    show = element(view, "#env-row-0 [phx-click=toggle_env_visibility]")
    assert render_click(show) =~ @saved

    log =
      capture_log(fn ->
        assert {{:function_clause, _}, _} =
                 catch_exit(render_click(view, "no_such_event", %{"value" => @typed}))
      end)

    assert log =~ "GenServer"
    assert log =~ "no_such_event"
    refute_values(log)
  end
end
