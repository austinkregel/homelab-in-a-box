defmodule HomelabWeb.Api.V1.BackupControllerTest do
  # Not async: the backup destination is configured through Settings, whose cache is
  # process-independent.
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.BackupTarget
  alias Homelab.Services.{BackupScheduler, BackupSupervisor}

  # Backups moved under `/api/v1/spaces/:space_id/...` — the top-level routes listed
  # and restored across every tenant. These tests keep asserting the same behaviours;
  # they just have to name the tenant now. Cross-tenant refusal is covered separately in
  # `backup_tenant_scope_test.exs`.
  setup %{conn: conn} do
    tenant = insert(:tenant)
    deployment = insert(:deployment, tenant: tenant)

    {:ok,
     conn: put_req_header(conn, "accept", "application/json"),
     tenant: tenant,
     deployment: deployment}
  end

  describe "GET /api/v1/spaces/:space_id/backups" do
    test "lists the tenant's backup jobs", %{conn: conn, tenant: tenant, deployment: deployment} do
      insert(:backup_job, deployment: deployment)

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/backups")
      assert %{"data" => jobs} = json_response(conn, 200)
      assert length(jobs) == 1
    end
  end

  describe "GET /api/v1/spaces/:space_id/backups/:id" do
    test "returns backup job by id", %{conn: conn, tenant: tenant, deployment: deployment} do
      job = insert(:backup_job, deployment: deployment)

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/backups/#{job.id}")
      assert %{"data" => data} = json_response(conn, 200)
      assert data["id"] == job.id
      assert data["status"] == "pending"
    end

    test "returns 404 for nonexistent job", %{conn: conn, tenant: tenant} do
      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/backups/999")
      assert json_response(conn, 404)
    end
  end

  describe "POST /api/v1/spaces/:space_id/backups" do
    test "creates a backup job", %{conn: conn, tenant: tenant, deployment: deployment} do
      now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

      conn =
        post(conn, ~p"/api/v1/spaces/#{tenant.id}/backups", %{
          "backup" => %{
            "deployment_id" => deployment.id,
            "scheduled_at" => now
          }
        })

      assert %{"data" => data} = json_response(conn, 201)
      assert data["status"] == "pending"
      assert data["deployment_id"] == deployment.id
    end
  end

  describe "POST /api/v1/spaces/:space_id/backups/:id/restore" do
    setup %{tenant: tenant} do
      BackupTarget.configure_local()
      template = insert(:app_template, slug: "api-restore")
      deployment = insert(:deployment, tenant: tenant, app_template: template)
      dir = BackupTarget.seed_service!("api-restore", %{"a.txt" => "original"})

      {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
      {:ok, dir: dir, job: job}
    end

    test "answers once the restore is queued, and the app's files come back", %{
      conn: conn,
      tenant: tenant,
      dir: dir,
      job: job
    } do
      File.write!(Path.join(dir, "a.txt"), "clobbered")

      path = ~p"/api/v1/spaces/#{tenant.id}/backups/#{job.id}"
      queued = post(conn, path <> "/restore")

      assert %{"data" => %{"id" => id, "restores" => [%{"status" => "pending"}]}} =
               json_response(queued, 202)

      assert id == job.id

      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic(job.deployment_id))
      start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})
      BackupScheduler.check_now()
      assert_receive {:backup_job_changed, _running}, 5_000
      assert_receive {:backup_job_changed, _ended}, 5_000

      assert %{"data" => %{"restores" => [%{"status" => "completed"}]}} =
               conn |> get(path) |> json_response(200)

      assert File.read!(Path.join(dir, "a.txt")) == "original"
    end

    test "refuses a second restore of an app that has one waiting", %{
      conn: conn,
      tenant: tenant,
      job: job
    } do
      path = ~p"/api/v1/spaces/#{tenant.id}/backups/#{job.id}/restore"
      assert json_response(post(conn, path), 202)

      assert %{"errors" => %{"detail" => detail}} = json_response(post(conn, path), 409)
      assert detail =~ "already being restored"
    end

    test "refuses a backup that does not say what it holds", %{
      conn: conn,
      tenant: tenant,
      deployment: deployment
    } do
      old =
        insert(:backup_job, deployment: deployment, status: :completed, manifest: %{"key" => "a"})

      conn = post(conn, ~p"/api/v1/spaces/#{tenant.id}/backups/#{old.id}/restore")
      assert %{"errors" => %{"detail" => detail}} = json_response(conn, 422)
      assert detail =~ "before HIAB backed up"
    end

    test "returns 404 for nonexistent backup", %{conn: conn, tenant: tenant} do
      conn = post(conn, ~p"/api/v1/spaces/#{tenant.id}/backups/99999/restore")
      assert json_response(conn, 404)
    end
  end

  describe "GET /api/v1/spaces/:space_id/backups with deployment_id filter" do
    test "filters backup jobs by deployment", %{
      conn: conn,
      tenant: tenant,
      deployment: deployment1
    } do
      deployment2 = insert(:deployment, tenant: tenant)
      insert(:backup_job, deployment: deployment1)
      insert(:backup_job, deployment: deployment2)

      conn =
        get(conn, ~p"/api/v1/spaces/#{tenant.id}/backups?deployment_id=#{deployment1.id}")

      assert %{"data" => jobs} = json_response(conn, 200)
      assert length(jobs) == 1
    end
  end
end
