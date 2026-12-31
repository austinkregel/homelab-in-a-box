defmodule HomelabWeb.Api.V1.DeploymentControllerTest do
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)

    # Creating a deployment ensures the ingress proxy. With no daemon and no
    # TRAEFIK_DNS_API_TOKEN that is a real failure these tests are not about, so state
    # the answer through the seam the saga's ingress step and `GatewayProvisioner` read.
    prev = Application.get_env(:homelab, :ingress_proxy_ensurer)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:homelab, :ingress_proxy_ensurer)
        fun -> Application.put_env(:homelab, :ingress_proxy_ensurer, fun)
      end
    end)

    :ok
  end

  setup %{conn: conn} do
    tenant = insert(:tenant)
    {:ok, conn: put_req_header(conn, "accept", "application/json"), tenant: tenant}
  end

  describe "GET /api/v1/spaces/:space_id/deployments" do
    test "lists deployments for tenant", %{conn: conn, tenant: tenant} do
      insert(:deployment, tenant: tenant)
      insert(:deployment, tenant: tenant)

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments")
      assert %{"data" => deployments} = json_response(conn, 200)
      assert length(deployments) == 2
    end

    test "does not include deployments from other tenants", %{conn: conn, tenant: tenant} do
      other_tenant = insert(:tenant)
      insert(:deployment, tenant: tenant)
      insert(:deployment, tenant: other_tenant)

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments")
      assert %{"data" => deployments} = json_response(conn, 200)
      assert length(deployments) == 1
    end
  end

  describe "POST /api/v1/spaces/:space_id/deployments" do
    test "creates deployment", %{conn: conn, tenant: tenant} do
      template = insert(:app_template)

      Homelab.Mocks.Orchestrator
      |> expect(:deploy, fn _spec -> {:ok, "container_abc123"} end)

      Homelab.Mocks.DnsProvider
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)

      conn =
        post(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments", %{
          "deployment" => %{
            "app_template_id" => template.id,
            "domain" => "app.friends.homelab.local"
          }
        })

      assert %{"data" => deployment} = json_response(conn, 201)
      assert deployment["tenant_id"] == tenant.id
    end

    test "returns 422 with invalid data", %{conn: conn, tenant: tenant} do
      conn =
        post(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments", %{
          "deployment" => %{}
        })

      assert json_response(conn, 422)
    end
  end

  describe "GET /api/v1/spaces/:space_id/deployments/:id" do
    test "returns deployment", %{conn: conn, tenant: tenant} do
      deployment = insert(:deployment, tenant: tenant)

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")
      assert %{"data" => data} = json_response(conn, 200)
      assert data["id"] == deployment.id
    end

    test "returns 404 for deployment in different tenant", %{conn: conn, tenant: tenant} do
      other_tenant = insert(:tenant)
      deployment = insert(:deployment, tenant: other_tenant)

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")
      assert json_response(conn, 404)
    end
  end

  describe "GET /api/v1/spaces/:space_id/deployments/:id JSON rendering" do
    test "redacts sensitive env vars in response", %{conn: conn, tenant: tenant} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          env_overrides: %{
            "DB_PASSWORD" => "super-secret",
            "API_TOKEN" => "tok-123",
            "SECRET_KEY" => "key-456",
            "PRIVATE_KEY" => "pk-789",
            "PUBLIC_KEY" => "pub-abc",
            "NORMAL_VAR" => "visible"
          }
        )

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")
      assert %{"data" => data} = json_response(conn, 200)

      env = data["env_overrides"]
      assert env["DB_PASSWORD"] == "***REDACTED***"
      assert env["API_TOKEN"] == "***REDACTED***"
      assert env["SECRET_KEY"] == "***REDACTED***"
      assert env["PRIVATE_KEY"] == "***REDACTED***"
      assert env["PUBLIC_KEY"] == "pub-abc"
      assert env["NORMAL_VAR"] == "visible"
    end

    test "handles nil env_overrides", %{conn: conn, tenant: tenant} do
      deployment = insert(:deployment, tenant: tenant, env_overrides: nil)

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")
      assert %{"data" => data} = json_response(conn, 200)
      assert data["env_overrides"] == %{}
    end
  end

  describe "DELETE /api/v1/spaces/:space_id/deployments/:id" do
    test "deletes deployment and returns 204", %{conn: conn, tenant: tenant} do
      deployment = insert(:deployment, tenant: tenant, status: :running)

      conn = delete(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")
      assert response(conn, 204)

      assert Homelab.Repo.get(Homelab.Deployments.Deployment, deployment.id) == nil
    end

    test "deletes deployment with external_id and orchestrator undeploy", %{
      conn: conn,
      tenant: tenant
    } do
      deployment =
        insert(:deployment, tenant: tenant, status: :running, external_id: "container_xyz")

      Homelab.Mocks.Orchestrator
      |> expect(:undeploy, fn "container_xyz" -> :ok end)

      conn = delete(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")
      assert response(conn, 204)

      assert Homelab.Repo.get(Homelab.Deployments.Deployment, deployment.id) == nil
    end

    test "returns 502 and keeps the row when undeploy fails", %{conn: conn, tenant: tenant} do
      deployment =
        insert(:deployment, tenant: tenant, status: :running, external_id: "container_down")

      Homelab.Mocks.Orchestrator
      |> expect(:undeploy, fn "container_down" -> {:error, :docker_down} end)

      conn = delete(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")
      assert response(conn, 502)

      assert Homelab.Repo.get(Homelab.Deployments.Deployment, deployment.id) != nil
    end

    test "returns 502 with the DNS provider's reason and keeps the app", context do
      %{conn: conn, tenant: tenant} = context
      deployment = insert(:deployment, tenant: tenant, status: :running, external_id: "running")

      insert(:dns_record,
        dns_zone: insert(:dns_zone, name: "example.com"),
        deployment: deployment,
        name: "app",
        scope: :internal,
        provider_record_id: "rec_app"
      )

      expect(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, "rec_app" ->
        {:error, {:api_error, 403, "read only"}}
      end)

      conn = delete(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")

      assert %{"errors" => %{"detail" => message}} = json_response(conn, 502)
      assert message =~ "app.example.com: Mock DNS answered 403: read only"
      assert Homelab.Repo.get(Homelab.Deployments.Deployment, deployment.id).status == :running
    end
  end
end
