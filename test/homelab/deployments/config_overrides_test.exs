defmodule Homelab.Deployments.ConfigOverridesTest do
  @moduledoc """
  The properties that used to be settable at create time and never again — or, for
  restart policy and replicas, never settable at all.
  """
  use ExUnit.Case, async: false

  alias Homelab.Deployments.{Access, Deployment, SpecBuilder}

  # SpecBuilder reaches Config.base_domain/0, which falls through to the settings cache
  # when no app-env override is set. These are pure struct-in/spec-out tests, so pin it
  # rather than depending on what another file left cached.
  setup do
    previous = Application.get_env(:homelab, :base_domain)
    Application.put_env(:homelab, :base_domain, "test.local")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, :base_domain, previous),
        else: Application.delete_env(:homelab, :base_domain)
    end)

    :ok
  end

  defp tenant do
    %Homelab.Tenants.Tenant{
      id: 1,
      slug: "friends",
      name: "Friends",
      status: :active,
      settings: %{}
    }
  end

  defp template(overrides \\ %{}) do
    Map.merge(
      %Homelab.Catalog.AppTemplate{
        id: 1,
        slug: "app",
        name: "App",
        version: "1.0",
        image: "app:1.0",
        exposure_mode: :sso_protected,
        auth_integration: true,
        default_env: %{},
        required_env: [],
        volumes: [],
        ports: [%{"container" => 8080, "protocol" => "tcp"}],
        resource_limits: %{},
        health_check: %{},
        depends_on: [],
        network_aliases: ["app"],
        command: ["serve"],
        entrypoint: ["/init"],
        source: "seeded"
      },
      overrides
    )
  end

  defp deployment(overrides \\ %{}) do
    t = Map.get(overrides, :app_template, template())

    Map.merge(
      %Deployment{
        id: 1,
        # Explicitly childless: SpecBuilder asks a donor for its children (their routes
        # go on ITS labels) and looks them up when the association is not loaded, which
        # these sandbox-free struct-in/spec-out tests cannot do.
        network_children: [],
        tenant: tenant(),
        tenant_id: 1,
        app_template: t,
        app_template_id: t.id,
        status: :running,
        domain: "app.homelab.local",
        env_vars: [],
        extra_routes: [],
        proxy_options: %{}
      },
      overrides
    )
  end

  describe "restart policy" do
    test "defaults to one that brings an app back after the daemon restarts" do
      assert Access.effective_restart_policy(deployment()) == "unless-stopped"
      assert {:ok, spec} = SpecBuilder.build(deployment())
      assert spec.restart_policy == "unless-stopped"
    end

    test "an override reaches the spec" do
      for policy <- ~w(no on-failure always) do
        assert {:ok, spec} = SpecBuilder.build(deployment(%{restart_policy_override: policy}))
        assert spec.restart_policy == policy
      end
    end

    test "a deploy gives up on a crashing app after three restarts, unless its policy was chosen" do
      assert {:ok, %{restarts_allowed: 3}} = SpecBuilder.build(deployment())

      assert {:ok, %{restarts_allowed: nil}} =
               SpecBuilder.build(deployment(%{restart_policy_override: "always"}))
    end

    test "choosing the default stores no override, and any other policy is stored" do
      assert Access.restart_policy_override("unless-stopped") == nil
      assert Access.restart_policy_override("") == nil
      assert Access.restart_policy_override(nil) == nil

      for policy <- ~w(no on-failure always),
          do: assert(Access.restart_policy_override(policy) == policy)
    end

    test "only Docker's vocabulary is accepted" do
      for policy <- ~w(no on-failure always unless-stopped) do
        assert change(%{restart_policy_override: policy}).valid?, "#{policy} should be valid"
      end

      refute change(%{restart_policy_override: "sometimes"}).valid?
    end
  end

  describe "replicas" do
    test "defaults to the single task that was hardcoded" do
      assert Access.effective_replicas(deployment()) == 1
      assert {:ok, spec} = SpecBuilder.build(deployment())
      assert spec.replicas == 1
    end

    test "an override reaches the spec" do
      assert {:ok, spec} = SpecBuilder.build(deployment(%{replicas_override: 3}))
      assert spec.replicas == 3
    end

    test "zero replicas is not a scale-to-nothing affordance" do
      refute change(%{replicas_override: 0}).valid?
    end

    test "scaling past one is rejected on Docker Engine" do
      # Engine cannot run a second task, so accepting the number would present as
      # "I asked for 3 and only one is serving".
      with_orchestrator(Homelab.Orchestrators.DockerEngine, fn ->
        refute change(%{replicas_override: 2}).valid?
        # One replica is what Engine already does, so it stays valid.
        assert change(%{replicas_override: 1}).valid?
      end)
    end

    test "scaling past one is allowed on Swarm" do
      with_orchestrator(Homelab.Orchestrators.DockerSwarm, fn ->
        assert change(%{replicas_override: 3}).valid?
      end)
    end

    test "scaling past one is rejected alongside host ports or host networking" do
      # Every task would bind the same host port; all but one fails to start, which
      # Swarm reports as a restarting task rather than as a conflict.
      with_orchestrator(Homelab.Orchestrators.DockerSwarm, fn ->
        refute change(%{replicas_override: 2, exposure_mode_override: "host"}).valid?
        refute change(%{replicas_override: 2, exposure_mode_override: "host_network"}).valid?
        assert change(%{replicas_override: 2, exposure_mode_override: "public"}).valid?
      end)
    end

    test "rejected when host mode comes from the TEMPLATE rather than an override" do
      # Adoption writes exposure to the template and leaves the override nil, so reading
      # only the override made this guard blind for every adopted deployment — the ones
      # most likely to be host-mode in the first place.
      with_orchestrator(Homelab.Orchestrators.DockerSwarm, fn ->
        host_template = template(%{exposure_mode: :host})

        refute change(%{replicas_override: 2}, host_template).valid?
        assert change(%{replicas_override: 2}, template(%{exposure_mode: :public})).valid?
      end)
    end
  end

  describe "command and entrypoint" do
    test "inherit the template when unset" do
      assert {:ok, spec} = SpecBuilder.build(deployment())
      assert spec.command == ["serve"]
      assert spec.entrypoint == ["/init"]
    end

    test "an override wins" do
      d = deployment(%{command_override: ["serve", "--debug"], entrypoint_override: ["/custom"]})
      assert {:ok, spec} = SpecBuilder.build(d)
      assert spec.command == ["serve", "--debug"]
      assert spec.entrypoint == ["/custom"]
    end

    test "an empty list is a value, not an absent one" do
      # Clearing an image's entrypoint is a real Docker instruction. If [] were treated
      # as nil it would silently inherit the template instead.
      d = deployment(%{command_override: [], entrypoint_override: []})
      assert {:ok, spec} = SpecBuilder.build(d)
      assert spec.command == []
      assert spec.entrypoint == []
    end
  end

  describe "network aliases" do
    test "inherit the template when unset" do
      assert {:ok, spec} = SpecBuilder.build(deployment())
      assert spec.network_aliases == ["app"]
    end

    test "an override wins, so a wrong adoption guess is fixable" do
      d = deployment(%{network_aliases_override: ["mysql", "db"]})
      assert {:ok, spec} = SpecBuilder.build(d)
      assert spec.network_aliases == ["mysql", "db"]
    end

    test "host networking still takes precedence over any alias" do
      # The daemon rejects a network-scoped alias in the host namespace; an override
      # must not be able to reintroduce one.
      d =
        deployment(%{
          exposure_mode_override: "host_network",
          network_aliases_override: ["mysql"]
        })

      assert {:ok, spec} = SpecBuilder.build(d)
      assert spec.network_aliases == []
    end
  end

  # --- helpers ---

  # The template is LOADED onto the struct, not just referenced by id. The replica guard
  # resolves the EFFECTIVE exposure — override first, template default otherwise — because
  # adoption writes exposure to the template and leaves the override nil, which made a
  # guard that read only the override blind for exactly those deployments. With no
  # template loaded it would have to fetch one, which these sandbox-free tests cannot do.
  defp change(attrs, template \\ nil) do
    data = %Deployment{app_template: template || template()}

    Deployment.changeset(data, Map.merge(%{tenant_id: 1, app_template_id: 1}, attrs))
  end

  defp with_orchestrator(module, fun) do
    previous = Application.get_env(:homelab, :orchestrator)
    Application.put_env(:homelab, :orchestrator, module)

    try do
      fun.()
    after
      if previous,
        do: Application.put_env(:homelab, :orchestrator, previous),
        else: Application.delete_env(:homelab, :orchestrator)
    end
  end
end
