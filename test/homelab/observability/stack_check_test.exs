defmodule Homelab.Observability.StackCheckTest do
  @moduledoc """
  What is asked of an app before HIAB uses it. The answers are the ones real apps gave;
  `Homelab.Observability.StackLinkDaemonTest` asks real ones.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Observability.{StackCheck, StackRoles}
  alias Homelab.StackDaemon

  setup :set_mox_global
  setup :verify_on_exit!

  @connect "/networks/homelab_tenant_observability/connect"
  @disconnect "/networks/homelab_tenant_observability/disconnect"

  setup do
    StackDaemon.start()
    %{tenant: insert(:tenant, slug: "observability")}
  end

  defp used(tenant, roles) do
    for role <- roles, into: %{}, do: {role, insert(:deployment, tenant: tenant)}
  end

  # What each app answers, by its path. Every request is sent to the test.
  defp answers(answers) do
    test_pid = self()

    Req.Test.stub(StackDaemon, fn conn ->
      send(test_pid, {conn.method, conn.host, conn.port, conn.request_path})
      {status, body} = Map.get(answers, conn.request_path, {200, ""})
      Plug.Conn.resp(conn, status, body)
    end)
  end

  defp grafana(version), do: {200, ~s({"database":"ok","version":"#{version}"})}

  defp logs(version),
    do:
      {200,
       ~s(go_goroutines 9\nvm_app_version{version="victoria-logs-x",short_version="v#{version}"} 1\n)}

  test "the stores take an empty batch where HIAB sends its signals", %{tenant: tenant} do
    answers(%{})

    used = used(tenant, [:metrics, :traces, :alerts])
    assert StackCheck.run(tenant, used, [:metrics]) == {:ok, false}

    host = "homelab_observability_#{used.metrics.app_template.slug}"
    assert_received {"POST", ^host, 8428, "/opentelemetry/v1/metrics"}
    assert_received {"POST", _, 10_428, "/insert/opentelemetry/v1/traces"}
    assert_received {"GET", _, 9093, "/-/healthy"}
  end

  test "nothing is asked, and no network joined, for a stack of HIAB's own", %{tenant: tenant} do
    StackDaemon.in_container(false)
    assert StackCheck.run(tenant, %{}, StackRoles.all()) == {:ok, false}
  end

  describe "the network" do
    test "is joined to ask, and stays joined when every app will do", %{tenant: tenant} do
      answers(%{})
      StackDaemon.on_network(false)

      assert StackCheck.run(tenant, used(tenant, [:metrics]), [:metrics]) == {:ok, true}
      assert_received {:posted, @connect}
      refute_received {:posted, @disconnect}
    end

    test "HIAB was on stays joined when one will not", %{tenant: tenant} do
      answers(%{"/opentelemetry/v1/metrics" => {400, ""}})

      assert {:error, {:apps_refused, _}} =
               StackCheck.run(tenant, used(tenant, [:metrics]), [:metrics])

      refute_received {:posted, @disconnect}
    end

    test "cannot be joined outside a container", %{tenant: tenant} do
      StackDaemon.in_container(false)

      assert StackCheck.run(tenant, used(tenant, [:metrics]), [:metrics]) ==
               {:error, :not_in_a_container}
    end
  end

  test "every app that will not do is named with why", %{tenant: tenant} do
    answers(%{
      "/insert/opentelemetry/v1/traces" => {404, ""},
      "/api/health" => grafana("12.0.0")
    })

    assert {:error, {:apps_refused, reasons}} =
             StackCheck.run(
               tenant,
               used(tenant, [:metrics, :traces, :dashboards]),
               StackRoles.all()
             )

    assert Enum.sort(reasons) == [
             "Grafana is 12.0.0, and HIAB's Grafana data sources need 11.6.11, 12.0.10, " <>
               "12.1.7, 12.2.5 or newer",
             "VictoriaTraces answered 404"
           ]
  end

  describe "a version" do
    defp refused(tenant, role, roles) do
      case StackCheck.run(tenant, used(tenant, [role]), roles) do
        {:ok, _} -> nil
        {:error, {:apps_refused, [reason]}} -> reason
      end
    end

    test "of Grafana has to be one HIAB's data sources run on", %{tenant: tenant} do
      for {version, fine?} <- [
            {"11.6.10", false},
            {"11.6.11", true},
            {"12.0.9", false},
            {"12.0.10", true},
            {"12.1.0", false},
            {"12.2.5", true},
            {"13.0.2", true}
          ] do
        answers(%{"/api/health" => grafana(version)})

        assert is_nil(refused(tenant, :dashboards, [:dashboards])) == fine?, version
      end
    end

    test "that is not told is refused", %{tenant: tenant} do
      for body <- ["not json", "{}"] do
        answers(%{"/api/health" => {200, body}})

        assert refused(tenant, :dashboards, [:dashboards]) ==
                 "Grafana did not say which version it is"
      end
    end

    test "of VictoriaLogs matters only beside Grafana", %{tenant: tenant} do
      answers(%{"/metrics" => logs("1.52.0")})

      assert refused(tenant, :logs, [:logs]) == nil
      assert refused(tenant, :logs, [:logs, :dashboards]) =~ "VictoriaLogs is 1.52.0"

      answers(%{"/metrics" => logs("1.54.0")})
      assert refused(tenant, :logs, [:logs, :dashboards]) == nil
    end
  end

  test "HIAB leaves a network it joined only to ask", %{tenant: tenant} do
    test_pid = self()

    # Off the network until it is joined, and on it from then on.
    stub(Homelab.Mocks.DockerClient, :post, fn path, _, _ ->
      send(test_pid, {:posted, path})
      StackDaemon.on_network(path == @connect)
      {:ok, ""}
    end)

    StackDaemon.on_network(false)
    answers(%{"/opentelemetry/v1/metrics" => {404, ""}})

    assert {:error, {:apps_refused, ["VictoriaMetrics answered 404"]}} =
             StackCheck.run(tenant, used(tenant, [:metrics]), [:metrics])

    assert_received {:posted, @connect}
    assert_received {:posted, @disconnect}
  end
end
