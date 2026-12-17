defmodule Homelab.Deployments.SpecBuilderCertResolverTest do
  @moduledoc """
  Whether a deployment's routers name the `letsencrypt` certificate resolver.

  Traefik is given that resolver only while `Infrastructure.acme_ready?/0` holds
  (`acme_cmd/1`). A router naming a resolver Traefik does not have is still served, and
  Traefik logs "Router uses a nonexistent certificate resolver" for it on every
  configuration reload, so the routers name it on the same decision.

  `async: false`: the ACME email is seeded into the settings cache, a global ETS table
  that every async `DataCase` wipes, and `:dns_readiness_check` is global app env.
  """
  use ExUnit.Case, async: false

  alias Homelab.Deployments.SpecBuilder

  @email_key "acme_email"

  setup do
    previous_base = Application.get_env(:homelab, :base_domain)
    previous_dns = Application.get_env(:homelab, :dns_readiness_check)
    Application.put_env(:homelab, :base_domain, "lab.example.com")
    Homelab.Settings.init_cache()
    :ets.delete(:homelab_settings_cache, @email_key)

    on_exit(fn ->
      Application.put_env(:homelab, :base_domain, previous_base)
      Application.put_env(:homelab, :dns_readiness_check, previous_dns)
      :ets.delete(:homelab_settings_cache, @email_key)
    end)
  end

  defp set_acme_email(email), do: :ets.insert(:homelab_settings_cache, {@email_key, email})

  defp domain_resolves(answer), do: Application.put_env(:homelab, :dns_readiness_check, answer)

  defp tenant do
    %Homelab.Tenants.Tenant{id: 1, slug: "media", name: "Media", status: :active, settings: %{}}
  end

  defp template(id, slug) do
    %Homelab.Catalog.AppTemplate{
      id: id,
      slug: slug,
      name: slug,
      version: "1",
      image: "#{slug}:1",
      exposure_mode: :public,
      auth_integration: false,
      default_env: %{},
      required_env: [],
      volumes: [],
      ports: [%{"container" => 8080, "protocol" => "tcp"}],
      resource_limits: %{"memory_mb" => 512, "cpu_shares" => 1024},
      backup_policy: %{},
      health_check: %{},
      depends_on: []
    }
  end

  defp deployment(id, slug, overrides) do
    template = template(id, slug)

    Map.merge(
      %Homelab.Deployments.Deployment{
        id: id,
        tenant: tenant(),
        tenant_id: 1,
        app_template: template,
        app_template_id: template.id,
        status: :pending,
        env_overrides: %{},
        domain: nil,
        network_children: [],
        secrets: []
      },
      overrides
    )
  end

  # Every router kind SpecBuilder emits: the base HTTP router, an extra path route, an
  # additional host, a TCP route, and a netns child's router carried on its donor.
  defp routed_donor do
    child =
      deployment(2, "child", %{
        domain: "child.lab.example.com",
        network_parent_id: 1
      })

    deployment(1, "app", %{
      domain: "app.lab.example.com",
      extra_routes: [%{"path_prefix" => "/ws", "port" => 6001}],
      additional_domains: [%{"host" => "app.example.org"}],
      tcp_routes: [%{"host" => "db.example.org", "port" => 5432}],
      network_children: [child]
    })
  end

  defp routers(labels) do
    for {key, _value} <- labels,
        [_, kind, name] <- [Regex.run(~r/^traefik\.(http|tcp)\.routers\.([^.]+)\.rule$/, key)],
        do: {kind, name}
  end

  defp resolver_labels(labels) do
    Enum.filter(labels, fn {key, _value} -> String.ends_with?(key, ".tls.certresolver") end)
  end

  defp labels do
    {:ok, spec} = SpecBuilder.build(routed_donor())
    spec.labels
  end

  defp assert_every_router(labels) do
    routers = routers(labels)

    assert Enum.sort(routers) == [
             {"http", "app-example-org"},
             {"http", "app-lab-example-com"},
             {"http", "app-lab-example-com-ws"},
             {"http", "child-lab-example-com"},
             {"tcp", "db-example-org-5432"}
           ]

    for {kind, name} <- routers do
      assert labels["traefik.#{kind}.routers.#{name}.tls"] == "true"
    end

    routers
  end

  test "no router names a resolver while no ACME email is set" do
    domain_resolves(true)

    labels = labels()
    assert_every_router(labels)
    assert resolver_labels(labels) == []
  end

  test "no router names a resolver while the base domain does not resolve" do
    set_acme_email("ops@example.com")
    domain_resolves(false)

    labels = labels()
    assert_every_router(labels)
    assert resolver_labels(labels) == []
  end

  test "every router names letsencrypt once ACME is ready" do
    set_acme_email("ops@example.com")
    domain_resolves(true)

    labels = labels()

    for {kind, name} <- assert_every_router(labels) do
      assert labels["traefik.#{kind}.routers.#{name}.tls.certresolver"] == "letsencrypt"
    end
  end

  # The decision is the one the resolver is rendered on, not a second copy of it.
  test "follows Infrastructure.acme_ready?/0 as the email is set" do
    domain_resolves(true)
    refute Homelab.Infrastructure.acme_ready?()
    assert resolver_labels(labels()) == []

    set_acme_email("ops@example.com")
    assert Homelab.Infrastructure.acme_ready?()
    assert length(resolver_labels(labels())) == 5
  end
end
