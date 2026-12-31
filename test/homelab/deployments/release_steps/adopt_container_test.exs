defmodule Homelab.Deployments.ReleaseSteps.AdoptContainerTest do
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{Environment, PermanentHome}
  alias Homelab.Deployments.ReleaseSteps.AdoptContainer

  setup :set_mox_global
  setup :verify_on_exit!

  defmodule StubOps do
    @behaviour Homelab.Deployments.Migrate.ContainerOps

    @impl true
    def restart_policy(id) do
      send(pid(), {:restart_policy, id})
      {:ok, "always"}
    end

    @impl true
    def set_restart_policy(id, name) do
      send(pid(), {:set_restart_policy, id, name})
      :ok
    end

    @impl true
    def stop(id, _t) do
      send(pid(), {:stop, id})
      :ok
    end

    @impl true
    def start(id) do
      send(pid(), {:start, id})
      :ok
    end

    @impl true
    def env(_id), do: {:ok, %{}}
    @impl true
    def image_env(_image), do: {:ok, %{}}

    @impl true
    def port_bindings(id) do
      send(pid(), {:port_bindings, id})

      {:ok,
       [%{"internal" => "5432", "external" => "5432", "protocol" => "tcp", "published" => true}]}
    end

    defp pid, do: Application.get_env(:homelab, :adopt_test_pid)
  end

  setup do
    base = Path.join(System.tmp_dir!(), "adoptctr-#{System.unique_integer([:positive])}")
    src = Path.join(base, "src")
    managed_root = Path.join(base, "managed")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "data.txt"), "important")

    Application.put_env(:homelab, :container_ops, StubOps)
    Application.put_env(:homelab, :managed_root, managed_root)
    Application.put_env(:homelab, :adopt_test_pid, self())

    # The cutover pulls the replacement's image before it touches the original.
    stub(Homelab.Mocks.Orchestrator, :pull, fn spec -> {:ok, "sha256:" <> spec.image} end)

    on_exit(fn ->
      Application.delete_env(:homelab, :container_ops)
      Application.delete_env(:homelab, :managed_root)
      Application.delete_env(:homelab, :adopt_test_pid)
      File.rm_rf(base)
    end)

    tenant = insert(:tenant, slug: "acme")

    template =
      insert(:app_template,
        slug: "adopted-pg",
        source: "adopted",
        exposure_mode: :host,
        required_env: [],
        default_env: %{},
        ports: [],
        volumes: [
          %{
            "container_path" => "/var/lib/postgresql/data",
            "source" => PermanentHome.volume_name("homelab-pg", "/var/lib/postgresql/data"),
            "type" => "volume"
          }
        ]
      )

    deployment =
      insert(:deployment,
        tenant: tenant,
        app_template: template,
        status: :pending,
        external_id: nil
      )

    targets = [
      %{
        "name" => "homelab-pg",
        "source" => src,
        "container_path" => "/var/lib/postgresql/data",
        "tier" => "preserve"
      }
    ]

    %{deployment: deployment, targets: targets, src: src}
  end

  defp step(deployment, targets) do
    %Homelab.Deployments.ReleaseStep{
      resource_handle: %{
        "container" => "old-pg",
        "restart_policy" => "always",
        "targets" => targets,
        "service" => "homelab-pg"
      }
    }
    |> then(&{&1, %{release: nil, deployment: deployment}})
  end

  test "cuts over: stops old, re-syncs data, deploys managed replacement with secrets", %{
    deployment: deployment,
    targets: targets
  } do
    Environment.put_platform(deployment.id, "POSTGRES_PASSWORD", "s3cret")

    stub(Homelab.Mocks.Orchestrator, :deploy, fn spec ->
      send(self(), {:deploy_env, spec.env})
      {:ok, "new-managed-id"}
    end)

    {s, ctx} = step(deployment, targets)
    assert {:ok, handle} = AdoptContainer.run(s, ctx)

    assert handle["external_id"] == "new-managed-id"
    assert handle["container"] == "old-pg"
    assert handle["original_restart_policy"] == "always"

    # Old container was quiesced+stopped BEFORE the new one deployed, and the stop comes
    # first — Docker rejects /update on a container with no running task.
    assert_received {:stop, "old-pg"}
    assert_received {:set_restart_policy, "old-pg", "no"}
    assert_received {:deploy_env, env}
    assert env["POSTGRES_PASSWORD"] == "s3cret"

    # Data re-synced into the permanent home.
    dest = PermanentHome.backing_dir("homelab-pg", "/var/lib/postgresql/data")
    assert File.read!(Path.join(dest, "data.txt")) == "important"

    # external_id persisted on the row.
    assert Deployments.get_deployment!(deployment.id).external_id == "new-managed-id"
  end

  test "with an observability stack, the replacement's log lines name the app", %{
    deployment: deployment,
    targets: targets
  } do
    space = insert(:tenant)
    Repo.insert!(%Homelab.Observability.Stack{tenant_id: space.id, retention_days: 30})
    test_pid = self()

    stub(Homelab.Mocks.Orchestrator, :deploy, fn spec ->
      send(test_pid, {:deployed, spec})
      {:ok, "new-managed-id"}
    end)

    {s, ctx} = step(deployment, targets)
    assert {:ok, _} = AdoptContainer.run(s, ctx)

    assert_received {:deployed, %{labels: labels, log_labels: [_ | _] = log_labels}}
    assert log_labels -- Map.keys(labels) == []
  end

  test "compensate undeploys the replacement and resumes the original (never removes it)", %{
    deployment: deployment
  } do
    test_pid = self()

    stub(Homelab.Mocks.Orchestrator, :undeploy, fn id ->
      send(test_pid, {:undeployed, id})
      :ok
    end)

    handle = %Homelab.Deployments.ReleaseStep{
      resource_handle: %{
        "external_id" => "new-managed-id",
        "deployment_id" => deployment.id,
        "container" => "old-pg",
        "original_restart_policy" => "always"
      }
    }

    assert :ok = AdoptContainer.compensate(handle, %{release: nil, deployment: deployment})

    # Replacement undeployed; original restarted with its original policy.
    assert_received {:undeployed, "new-managed-id"}
    assert_received {:set_restart_policy, "old-pg", "always"}
    assert_received {:start, "old-pg"}
    # The original id is NEVER passed to undeploy.
    refute_received {:undeployed, "old-pg"}

    assert Deployments.get_deployment!(deployment.id).external_id == nil
  end

  # An in-place adoption never copied the data anywhere: the managed container mounts the
  # ORIGINAL directory. Re-syncing it would copy the directory onto itself, via a copy
  # engine that is not built to have its source and destination be the same bytes.
  test "an in_place target is not re-synced into a permanent home", %{
    deployment: deployment,
    targets: [target],
    src: src
  } do
    Application.put_env(:homelab, :migrate_copy_engine, __MODULE__.ExplodingEngine)
    on_exit(fn -> Application.delete_env(:homelab, :migrate_copy_engine) end)

    stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:ok, "new-managed-id"} end)

    {s, ctx} = step(deployment, [Map.put(target, "strategy", "in_place")])

    assert {:ok, handle} = AdoptContainer.run(s, ctx)
    assert handle["external_id"] == "new-managed-id"

    # The old container is still stopped before cutover — two writers on one directory is
    # exactly what in-place must avoid.
    assert_received {:stop, "old-pg"}

    # No permanent home was created, and the original data is untouched.
    refute File.exists?(PermanentHome.backing_dir("homelab-pg", "/var/lib/postgresql/data"))
    assert File.read!(Path.join(src, "data.txt")) == "important"
  end

  # SpecBuilder binds only the ports flagged `published`. An imported binding that loses
  # the flag is silently dropped, and the adopted service comes up unreachable on the very
  # ports it used to serve — with nothing anywhere saying so.
  test "an imported host port is actually bound on the replacement", %{
    deployment: deployment,
    targets: targets
  } do
    test_pid = self()

    stub(Homelab.Mocks.Orchestrator, :deploy, fn spec ->
      send(test_pid, {:spec_ports, spec.ports})
      {:ok, "new-managed-id"}
    end)

    {s, ctx} = step(deployment, targets)
    assert {:ok, _handle} = AdoptContainer.run(s, ctx)

    assert_received {:spec_ports, ports}
    assert [%{internal: "5432", external: "5432"}] = ports
  end

  defmodule ExplodingEngine do
    @behaviour Homelab.Deployments.Migrate.CopyEngine

    @impl true
    def migrate(source, dest, _opts) do
      raise "copy engine must not run for an in_place target (#{source} -> #{dest})"
    end
  end
end
