defmodule Homelab.Deployments.CreateAndDeployReleaseAcmeTest do
  @moduledoc """
  `create_and_deploy_release/2` decides whether ACME is ready before it opens its
  transaction.

  `Infrastructure.acme_ready?/0` asks public DNS whether the base domain resolves, and
  each lookup may wait up to `DnsReadiness`'s timeout. The pre-flight builds every spec
  inside the create-and-plan transaction, so asking there would hold the transaction and
  its connection open across DNS. The answer reaches the pre-flight as
  `SpecBuilder.build/2`'s `acme_ready?:` option.

  `async: false`: `:dns_readiness_check` and `:base_domain` are global app env.
  """
  use Homelab.DataCase, async: false
  use Oban.Testing, repo: Homelab.ObanRepo

  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Infrastructure

  setup do
    previous =
      Map.new([:base_domain, :dns_readiness_check], fn key ->
        {key, Application.fetch_env(:homelab, key)}
      end)

    Application.put_env(:homelab, :base_domain, "lab.example.com")

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:homelab, key, value)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
    test_pid = self()

    Application.put_env(:homelab, :dns_readiness_check, fn domain ->
      send(test_pid, {:dns_lookup, domain, Repo.in_transaction?()})
      true
    end)

    %{tenant: insert(:tenant, slug: "acme")}
  end

  defp routed_template(attrs \\ []) do
    insert(
      :app_template,
      Keyword.merge(
        [
          exposure_mode: :public,
          required_env: [],
          default_env: %{},
          volumes: [],
          ports: [%{"container" => 8080, "protocol" => "tcp"}]
        ],
        attrs
      )
    )
  end

  defp lookups do
    receive do
      {:dns_lookup, domain, in_transaction?} -> [{domain, in_transaction?} | lookups()]
    after
      0 -> []
    end
  end

  test "asks DNS once, outside the transaction, for a routed app and its companion", %{
    tenant: tenant
  } do
    refute Repo.in_transaction?()

    {:ok, companion} =
      Deployments.create_deployment(%{
        tenant_id: tenant.id,
        app_template_id: routed_template().id,
        domain: "db.lab.example.com"
      })

    assert {:ok, %{deployment: deployment}} =
             Deployments.create_and_deploy_release(
               %{
                 tenant_id: tenant.id,
                 app_template_id: routed_template().id,
                 domain: "app.lab.example.com"
               },
               [companion]
             )

    assert deployment.id
    assert lookups() == [{"lab.example.com", false}]
  end

  test "a spec that cannot be built still fails the pre-flight", %{tenant: tenant} do
    assert {:error, {:missing_required_env, ["MUST_HAVE_KEY"]}} =
             Deployments.create_and_deploy_release(%{
               tenant_id: tenant.id,
               app_template_id: routed_template(required_env: ["MUST_HAVE_KEY"]).id,
               domain: "app.lab.example.com"
             })

    assert Enum.all?(lookups(), fn {_domain, in_transaction?} -> not in_transaction? end)
  end

  describe "SpecBuilder.build/2 with acme_ready?" do
    setup %{tenant: tenant} do
      {:ok, deployment} =
        Deployments.create_deployment(%{
          tenant_id: tenant.id,
          app_template_id: routed_template().id,
          domain: "app.lab.example.com"
        })

      %{deployment: Deployments.get_deployment!(deployment.id)}
    end

    @resolver "traefik.http.routers.app-lab-example-com.tls.certresolver"

    test "names the resolver on the answer it is given, without asking DNS", %{
      deployment: deployment
    } do
      assert {:ok, ready} = SpecBuilder.build(deployment, acme_ready?: true)
      assert ready.labels["traefik.http.routers.app-lab-example-com.tls"] == "true"
      assert ready.labels[@resolver] == "letsencrypt"

      assert {:ok, held_back} = SpecBuilder.build(deployment, acme_ready?: false)
      assert held_back.labels["traefik.http.routers.app-lab-example-com.tls"] == "true"
      refute Map.has_key?(held_back.labels, @resolver)

      assert lookups() == []
    end

    test "asks Infrastructure.acme_ready?/0 when given no answer", %{deployment: deployment} do
      assert {:ok, spec} = SpecBuilder.build(deployment)
      assert spec.labels[@resolver] == "letsencrypt"
      assert lookups() == [{"lab.example.com", false}]
    end

    test "refuses an option it does not know", %{deployment: deployment} do
      assert_raise ArgumentError, fn -> SpecBuilder.build(deployment, acme_ready: true) end
    end
  end
end
