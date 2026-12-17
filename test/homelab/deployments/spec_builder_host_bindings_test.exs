defmodule Homelab.Deployments.SpecBuilderHostBindingsTest do
  # No DataCase: these structs are built by hand and the sandbox is never checked out, so
  # a Repo call from `host_bindings/1` would fail the test rather than pass unnoticed.
  use ExUnit.Case, async: true

  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments.Deployment
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Tenants.Tenant

  # A git server: HTTP on 3000 behind the proxy, SSH on 22 published as 2222.
  @git_ports [
    %{"internal" => "3000", "external" => "3000", "published" => true, "role" => "web"},
    %{"internal" => "22", "external" => "2222", "published" => true, "role" => "ssh"}
  ]

  defp deployment(exposure, overrides \\ %{}) do
    tenant = %Tenant{id: 1, slug: "home", name: "Home", status: :active, settings: %{}}

    template = %AppTemplate{
      id: 1,
      slug: "gitea",
      name: "Gitea",
      image: "gitea/gitea:1.22",
      exposure_mode: exposure,
      ports: @git_ports,
      required_env: [],
      volumes: []
    }

    Map.merge(
      %Deployment{
        id: 1,
        tenant: tenant,
        tenant_id: tenant.id,
        app_template: template,
        app_template_id: template.id,
        domain: "git.home.example",
        env_overrides: %{},
        network_children: [],
        secrets: []
      },
      overrides
    )
  end

  defp bound(bindings), do: Enum.map(bindings, &{&1.internal, &1.external, &1.protocol})

  test "a public deployment binds every published port, the routed one included" do
    assert bound(SpecBuilder.host_bindings(deployment(:public))) == [
             {"3000", "3000", "tcp"},
             {"22", "2222", "tcp"}
           ]
  end

  test "a protected deployment drops the port the proxy guards and keeps the rest" do
    for mode <- [:sso_protected, :private] do
      assert bound(SpecBuilder.host_bindings(deployment(mode))) == [{"22", "2222", "tcp"}]
    end
  end

  test "an unpublished port is not bound" do
    ports = Enum.map(@git_ports, &Map.put(&1, "published", false))

    assert SpecBuilder.host_bindings(deployment(:public, %{ports_override: ports})) == []
  end

  test "a netns child binds nothing, whatever it publishes" do
    assert SpecBuilder.host_bindings(deployment(:public, %{network_parent_id: 7})) == []
  end

  test "host networking and internal deployments bind nothing" do
    assert SpecBuilder.host_bindings(deployment(:host_network)) == []
    assert SpecBuilder.host_bindings(deployment(:service)) == []
  end

  test "build/1 publishes exactly the bindings host_bindings/1 reports" do
    for mode <- [:public, :sso_protected, :host] do
      deployment = deployment(mode)
      {:ok, spec} = SpecBuilder.build(deployment)

      assert spec.ports == SpecBuilder.host_bindings(deployment)
    end
  end
end
