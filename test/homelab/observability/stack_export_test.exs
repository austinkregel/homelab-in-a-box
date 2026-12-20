defmodule Homelab.Observability.StackExportTest do
  @moduledoc """
  What HIAB does about the observability stack when it starts. The export itself is started
  in a peer node in `Homelab.ObservabilityTest`; here it is asked for with endpoints that
  are off, or not at all.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory
  import Mox

  alias Homelab.Mocks.DockerClient
  alias Homelab.Notifications.Notification
  alias Homelab.Observability
  alias Homelab.Observability.{Stack, StackExport, StackMember}

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    previous = Application.get_env(:homelab, Observability)
    hostname = System.get_env("HOSTNAME")
    System.put_env("HOSTNAME", "a1b2c3d4e5f6")
    Application.delete_env(:homelab, Observability)
    insert(:user, role: :admin)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, Observability, previous),
        else: Application.delete_env(:homelab, Observability)

      Application.delete_env(:homelab, StackExport)

      if hostname, do: System.put_env("HOSTNAME", hostname), else: System.delete_env("HOSTNAME")
    end)
  end

  # A stack with the given roles in it, none of them deployed.
  defp stack!(roles, attrs \\ []) do
    tenant = insert(:tenant, slug: "obs")

    stack =
      Repo.insert!(struct!(%Stack{tenant_id: tenant.id, retention_days: 30}, attrs))

    for role <- roles do
      deployment = insert(:deployment, tenant: tenant, domain: nil)
      Repo.insert!(%StackMember{stack_id: stack.id, deployment_id: deployment.id, role: role})
    end

    stack
  end

  defp daemon(connect) do
    stub(DockerClient, :get, fn
      "/info", _ -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      "/networks/homelab_tenant_obs", _ -> {:ok, %{"Driver" => "bridge"}}
      "/containers/a1b2c3d4e5f6/json", _ -> {:ok, %{"NetworkSettings" => %{"Networks" => %{}}}}
    end)

    stub(DockerClient, :post, fn "/networks/homelab_tenant_obs/connect", _, _ -> connect end)
  end

  test "without a stack the daemon is asked nothing" do
    assert StackExport.start_link([]) == :ignore
    refute Observability.enabled?(Observability.current())
    assert StackExport.failure() == nil
  end

  test "a stack that is off is left alone" do
    stack!([:metrics], enabled: false)
    assert StackExport.start_link([]) == :ignore
  end

  test "an endpoint from the environment is used instead of the stack" do
    stack!([:metrics])

    config = %{traces: nil, metrics: "http://elsewhere:8428/v1/metrics", logs: nil}
    Application.put_env(:homelab, Observability, config)

    assert StackExport.start_link([]) == :ignore
    assert Observability.current() == config
  end

  test "HIAB starts without the export when it cannot join, and tells every admin once" do
    stack!([:metrics, :logs, :traces])
    daemon({:error, {:http_error, 500, "refused"}})

    log = capture_log(fn -> assert StackExport.start_link([]) == :ignore end)

    assert log =~ "HIAB is not sending its traces, metrics and logs"
    assert log =~ "refused"
    refute Observability.enabled?(Observability.current())

    assert [%{title: "Observability stack needs attention", link: link}] = Repo.all(Notification)
    assert link == "/settings?section=observability"
    assert StackExport.failure() =~ "refused"
  end

  test "a signal whose app was deleted is logged, and nobody is notified" do
    stack!([:rules])
    daemon({:ok, ""})

    log = capture_log(fn -> assert StackExport.start_link([]) == :ignore end)

    for signal <- ~w(traces metrics logs),
        do:
          assert(log =~ "HIAB does not send its #{signal}: the app that stores them was deleted")

    assert Repo.all(Notification) == []
  end

  test "runs once settings are migrated, and before what records metrics for the export" do
    ids = Enum.map(Homelab.Application.children(), &Supervisor.child_spec(&1, []).id)
    position = fn id -> Enum.find_index(ids, &(&1 == id)) end

    assert position.(StackExport) > position.(Homelab.MigrationRunner)
    assert position.(StackExport) < position.(Observability.MetricsBridge)
    assert position.(StackExport) < position.(HomelabWeb.Endpoint)
  end

  test "nothing records metrics while they are not exported" do
    assert HomelabWeb.Telemetry.start_otlp_bridge() == :ignore
  end
end
