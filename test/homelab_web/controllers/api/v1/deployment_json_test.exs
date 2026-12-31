defmodule HomelabWeb.Api.V1.DeploymentJSONTest do
  use ExUnit.Case, async: true

  alias HomelabWeb.Api.V1.DeploymentJSON
  import Homelab.Factory, only: [env_vars: 1, env_vars: 2]

  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments.{Deployment, EnvVar}

  defp deployment(attrs \\ %{}) do
    defaults = %Deployment{
      id: 1,
      status: :running,
      domain: "app.tenant.homelab.local",
      external_id: "ext-123",
      tenant_id: 10,
      app_template_id: 20,
      app_template: %AppTemplate{default_env: %{}},
      env_vars: env_vars(%{"FOO" => "bar"}),
      last_reconciled_at: ~U[2026-06-26 12:00:00Z],
      error_message: nil,
      inserted_at: ~N[2026-06-01 00:00:00],
      updated_at: ~N[2026-06-02 00:00:00]
    }

    struct(defaults, attrs)
  end

  describe "show/1" do
    test "wraps a single deployment under :data" do
      result = DeploymentJSON.show(%{deployment: deployment()})

      assert %{data: data} = result
      assert is_map(data)
    end

    test "renders all expected fields" do
      d = deployment()
      %{data: data} = DeploymentJSON.show(%{deployment: d})

      assert data.id == d.id
      assert data.status == d.status
      assert data.domain == d.domain
      assert data.external_id == d.external_id
      assert data.tenant_id == d.tenant_id
      assert data.app_template_id == d.app_template_id
      assert data.last_reconciled_at == d.last_reconciled_at
      assert data.error_message == d.error_message
      assert data.inserted_at == d.inserted_at
      assert data.updated_at == d.updated_at
    end

    test "exposes exactly the documented key set" do
      %{data: data} = DeploymentJSON.show(%{deployment: deployment()})

      assert Map.keys(data) |> Enum.sort() ==
               Enum.sort([
                 :id,
                 :status,
                 :domain,
                 :external_id,
                 :tenant_id,
                 :app_template_id,
                 :env,
                 :last_reconciled_at,
                 :error_message,
                 :inserted_at,
                 :updated_at
               ])
    end

    test "has the variables set on the deployment, and a value for the ones that are not secret" do
      d =
        deployment(%{
          env_vars: env_vars(%{"APP_ENV" => "production", "DB_PASSWORD" => "hunter2"})
        })

      %{data: data} = DeploymentJSON.show(%{deployment: d})

      assert data.env == %{
               "APP_ENV" => %{secret: false, value: "production"},
               "DB_PASSWORD" => %{secret: true}
             }
    end

    test "goes by the mark of a variable, not by its name" do
      d =
        deployment(%{
          env_vars:
            env_vars(%{"PLAIN" => "really-private"}, secret: true) ++
              env_vars(%{"PUBLIC_TOKEN" => "fine"}, secret: false)
        })

      %{data: data} = DeploymentJSON.show(%{deployment: d})
      assert data.env["PLAIN"] == %{secret: true}
      assert data.env["PUBLIC_TOKEN"] == %{secret: false, value: "fine"}
    end

    test "says so of a variable that cannot be read" do
      unreadable = %EnvVar{key: "OLD", value: "from-another-key", origin: :operator}
      %{data: data} = DeploymentJSON.show(%{deployment: deployment(%{env_vars: [unreadable]})})
      assert data.env == %{"OLD" => %{secret: true, readable: false}}
    end

    test "leaves out what only the template says" do
      template = %AppTemplate{default_env: %{"TZ" => "UTC"}}
      d = deployment(%{env_vars: [], app_template: template})
      %{data: data} = DeploymentJSON.show(%{deployment: d})
      assert data.env == %{}
    end

    test "preserves nil optional fields" do
      d =
        deployment(%{
          external_id: nil,
          last_reconciled_at: nil,
          error_message: nil
        })

      %{data: data} = DeploymentJSON.show(%{deployment: d})

      assert data.external_id == nil
      assert data.last_reconciled_at == nil
      assert data.error_message == nil
    end

    test "includes error_message when present" do
      d = deployment(%{status: :error, error_message: "container crashed"})
      %{data: data} = DeploymentJSON.show(%{deployment: d})

      assert data.status == :error
      assert data.error_message == "container crashed"
    end
  end

  describe "index/1" do
    test "wraps a list of deployments under :data" do
      ds = [deployment(%{id: 1}), deployment(%{id: 2})]
      result = DeploymentJSON.index(%{deployments: ds})

      assert %{data: list} = result
      assert is_list(list)
      assert length(list) == 2
      assert Enum.map(list, & &1.id) == [1, 2]
    end

    test "returns an empty list for no deployments" do
      assert DeploymentJSON.index(%{deployments: []}) == %{data: []}
    end

    test "applies the same data shaping (including what is secret) per element" do
      ds = [deployment(%{id: 1, env_vars: env_vars(%{"SECRET" => "s", "OK" => "v"})})]
      %{data: [data]} = DeploymentJSON.index(%{deployments: ds})

      assert data.env == %{"SECRET" => %{secret: true}, "OK" => %{secret: false, value: "v"}}
    end
  end
end
