defmodule HomelabWeb.Api.V1.HealthStatusTest do
  @moduledoc """
  `GET /api/v1/health` reports the checks `Homelab.SystemStatus` makes, and answers 200
  while the database does, whatever else is wrong.
  """
  use HomelabWeb.ConnCase, async: false

  setup %{conn: conn} do
    {:ok, conn: put_req_header(conn, "accept", "application/json")}
  end

  test "reports the database, Docker and each background service", %{conn: conn} do
    # The test config's Docker client cannot reach a daemon, and tests start no
    # background services.
    conn = get(conn, ~p"/api/v1/health")

    assert %{"services" => services} = json_response(conn, 200)

    assert services == %{
             "database" => "ok",
             "docker" => "unreachable",
             "docker_event_listener" => "not_running",
             "backup_scheduler" => "not_running",
             "cert_manager" => "not_running"
           }
  end

  test "a running service is reported running", %{conn: conn} do
    Process.register(self(), Homelab.Services.BackupScheduler)

    conn = get(conn, ~p"/api/v1/health")

    assert json_response(conn, 200)["services"]["backup_scheduler"] == "running"
  end
end
