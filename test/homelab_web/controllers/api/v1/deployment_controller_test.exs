defmodule HomelabWeb.Api.V1.DeploymentControllerTest do
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Releases}
  alias Homelab.Repo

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
    test "has no value for a secret variable", %{conn: conn, tenant: tenant} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          env_vars:
            env_vars(%{
              "DB_PASSWORD" => "super-secret",
              "API_TOKEN" => "tok-123",
              "SECRET_KEY" => "key-456",
              "PRIVATE_KEY" => "pk-789",
              "PUBLIC_KEY" => "pub-abc",
              "NORMAL_VAR" => "visible"
            })
        )

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")
      assert %{"data" => data} = json_response(conn, 200)

      for key <- ~w(DB_PASSWORD API_TOKEN SECRET_KEY PRIVATE_KEY),
          do: assert(data["env"][key] == %{"secret" => true}, key)

      assert data["env"]["PUBLIC_KEY"] == %{"secret" => false, "value" => "pub-abc"}
      assert data["env"]["NORMAL_VAR"] == %{"secret" => false, "value" => "visible"}
    end

    test "lists each deployment's own variables", %{conn: conn, tenant: tenant} do
      a = insert(:deployment, tenant: tenant, env_vars: env_vars(%{"NAME" => "a"}))
      b = insert(:deployment, tenant: tenant, env_vars: env_vars(%{"NAME" => "b"}))

      conn = get(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments")
      env = for %{"id" => id, "env" => env} <- json_response(conn, 200)["data"], do: {id, env}

      assert Map.new(env) == %{
               a.id => %{"NAME" => %{"secret" => false, "value" => "a"}},
               b.id => %{"NAME" => %{"secret" => false, "value" => "b"}}
             }
    end
  end

  describe "the environment in a write" do
    defp update(conn, deployment, attrs) do
      put(conn, ~p"/api/v1/spaces/#{deployment.tenant_id}/deployments/#{deployment.id}", %{
        "deployment" => attrs
      })
    end

    test "env sets what it names and leaves the rest", %{conn: conn, tenant: tenant} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          env_vars: env_vars(%{"DB_PASSWORD" => "old", "KEEP" => "kept"})
        )

      conn =
        update(conn, deployment, %{
          "env" => %{
            "DB_PASSWORD" => "new",
            "PORT" => 8080,
            "REGION" => %{"value" => "eu", "secret" => false}
          }
        })

      # A new variable is secret unless it is said not to be.
      assert json_response(conn, 200)["data"]["env"] == %{
               "DB_PASSWORD" => %{"secret" => true},
               "KEEP" => %{"secret" => false, "value" => "kept"},
               "PORT" => %{"secret" => true},
               "REGION" => %{"secret" => false, "value" => "eu"}
             }

      assert env_of(deployment) ==
               %{"DB_PASSWORD" => "new", "KEEP" => "kept", "PORT" => "8080", "REGION" => "eu"}
    end

    test "env_remove removes what it names", %{conn: conn, tenant: tenant} do
      deployment =
        insert(:deployment, tenant: tenant, env_vars: env_vars(%{"A" => "1", "B" => "2"}))

      conn = update(conn, deployment, %{"env_remove" => ["A"]})
      assert Map.keys(json_response(conn, 200)["data"]["env"]) == ["B"]
      assert env_of(deployment) == %{"B" => "2"}
    end

    test "env_overrides is refused, and nothing of the request is done",
         %{conn: conn, tenant: tenant} do
      deployment =
        insert(:deployment,
          tenant: tenant,
          domain: "before.example.com",
          env_vars: env_vars(%{"A" => "1"})
        )

      conn =
        update(conn, deployment, %{
          "domain" => "after.example.com",
          "env_overrides" => %{"A" => "sent-by-an-old-client"}
        })

      body = json_response(conn, 422)
      assert [message] = body["errors"]["env_overrides"]
      assert message =~ "send the variables to set as env,"
      refute inspect(body) =~ "sent-by-an-old-client"

      assert env_of(deployment) == %{"A" => "1"}
      assert Repo.reload!(deployment).domain == "before.example.com"
    end

    test "env_overrides is refused for a new deployment too", %{conn: conn, tenant: tenant} do
      conn =
        post(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments", %{
          "deployment" => %{
            "app_template_id" => insert(:app_template).id,
            "env_overrides" => %{}
          }
        })

      assert [_] = json_response(conn, 422)["errors"]["env_overrides"]
      assert Repo.all(Deployment) == []
    end

    test "what makes no sense is refused without its values", %{conn: conn, tenant: tenant} do
      deployment = insert(:deployment, tenant: tenant, env_vars: env_vars(%{"A" => "1"}))

      for {attrs, field} <- [
            {%{"env" => %{"B" => ["private-value"]}}, "env"},
            {%{"env" => %{"B" => %{"valeu" => "private-value"}}}, "env"},
            {%{"env" => %{"B=C" => "private-value"}}, "env"},
            {%{"env" => "private-value"}, "env"},
            {%{"env" => %{"A" => "private-value"}, "env_remove" => ["A"]}, "env"},
            {%{"env" => %{"B" => "private-value"}, "env_remove" => ["NOT_THERE"]}, "env"},
            {%{"env_remove" => "A"}, "env_remove"}
          ] do
        body = conn |> update(deployment, attrs) |> json_response(422)
        assert [_ | _] = body["errors"][field], inspect(attrs)
        refute inspect(body) =~ "private-value"
      end

      assert env_of(deployment) == %{"A" => "1"}
    end
  end

  test "the app HIAB signs in at can't be put on SSO", %{conn: conn, tenant: tenant} do
    Homelab.Settings.set("oidc_issuer", "https://id.example.com/application/o/hiab/")
    Homelab.Settings.set("forward_auth_address", "https://id.example.com/api/verify")
    app = insert(:deployment, tenant: tenant, domain: "id.example.com")

    body =
      conn |> update(app, %{"exposure_mode_override" => "sso_protected"}) |> json_response(422)

    assert [why] = body["errors"]["exposure_mode_override"]
    assert why =~ "People sign in at this app."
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

    test "returns 409 and removes nothing while the app is moved onto its own network",
         %{conn: conn, tenant: tenant} do
      deployment =
        insert(:deployment, tenant: tenant, status: :running, external_id: "container_moving")

      {:ok, _move} =
        Releases.plan_release(deployment, [%{type: :app_container}],
          plan: %{"kind" => Deployments.route_move_kind()}
        )

      deny(Homelab.Mocks.Orchestrator, :undeploy, 1)

      conn = delete(conn, ~p"/api/v1/spaces/#{tenant.id}/deployments/#{deployment.id}")
      assert json_response(conn, 409)
      assert Repo.get(Deployment, deployment.id)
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
