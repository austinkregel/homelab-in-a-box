defmodule Homelab.Orchestrators.DockerEngineReplaceHealthWaitTest do
  @moduledoc """
  Redeploying a single container with a healthcheck over a running one, when the new
  container reports unhealthy before it is healthy.

  The real `DockerEngine` runs against `Homelab.Test.NetnsDaemon`, which reports a
  planned sequence of health statuses for a new container.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox

  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Test.NetnsDaemon

  setup :set_mox_global
  setup :verify_on_exit!

  @deployment_id "42"

  setup do
    previous =
      for key <- [:docker_client, :await_health_interval_ms, :await_health_timeout_ms],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    # A replacement still not healthy at this deadline has failed.
    Application.put_env(:homelab, :await_health_timeout_ms, 200)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:homelab, key, v)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)

    # The container the redeploy replaces, healthy and running.
    assert {:ok, old} = DockerEngine.deploy(spec())
    assert [%{id: ^old, state: "running"}] = NetnsDaemon.containers(daemon)

    %{daemon: daemon, old: old}
  end

  defp spec(overrides \\ %{}), do: Map.merge(base_spec(), overrides)

  defp base_spec do
    %{
      service_name: "myapp",
      image: "nginx:latest",
      network: "myapp_net",
      env: %{},
      labels: %{"homelab.managed" => "true", "homelab.deployment_id" => @deployment_id},
      memory_limit: 0,
      cpu_limit: 0,
      volumes: [],
      ports: [],
      health_check: %{"Test" => ["CMD", "true"]}
    }
  end

  test "a replacement that is unhealthy before it is healthy replaces the previous one", ctx do
    NetnsDaemon.plan(ctx.daemon, @deployment_id, %{
      health: ["starting", "unhealthy", "unhealthy", "healthy"]
    })

    assert {:ok, new} = DockerEngine.deploy(spec())

    assert new != ctx.old
    assert [%{id: ^new, name: "myapp", state: "running"}] = NetnsDaemon.containers(ctx.daemon)
    assert NetnsDaemon.overlap(ctx.daemon) == []
  end

  test "a replacement still unhealthy at the deadline is removed and the previous one runs",
       ctx do
    NetnsDaemon.plan(ctx.daemon, @deployment_id, %{health: ["starting", "unhealthy"]})

    assert {:error, {:replacement_not_proven, new, {:unhealthy, _output}}} =
             DockerEngine.deploy(spec())

    assert new != ctx.old

    assert [%{id: old, name: "myapp", state: "running"}] = NetnsDaemon.containers(ctx.daemon)
    assert old == ctx.old
    assert NetnsDaemon.overlap(ctx.daemon) == []
  end

  # `unless-stopped` never gives up on it, so it never exits for good.
  test "a replacement that crashes at every start fails after its restarts, not at the deadline",
       ctx do
    Application.put_env(:homelab, :await_health_timeout_ms, 60_000)
    NetnsDaemon.plan(ctx.daemon, @deployment_id, %{health: ["starting"], restarts_every_ms: 5})

    assert {:error, {:replacement_not_proven, new, {:restarted, restarts}}} =
             DockerEngine.deploy(spec(%{restarts_allowed: 3}))

    assert new != ctx.old
    assert restarts > 3

    assert [%{id: old, name: "myapp", state: "running"}] = NetnsDaemon.containers(ctx.daemon)
    assert old == ctx.old
  end

  test "a replacement that comes up within its restarts replaces the previous one", ctx do
    NetnsDaemon.plan(ctx.daemon, @deployment_id, %{
      health: ["starting", "starting", "healthy"],
      restarts_after_ms: 1
    })

    assert {:ok, new} = DockerEngine.deploy(spec(%{restarts_allowed: 3}))
    assert [%{id: ^new, state: "running"}] = NetnsDaemon.containers(ctx.daemon)
  end

  # Whoever chose `always` may count on an app that exits until the one it needs is up.
  test "without a limit, a replacement has until the deadline however often it restarts", ctx do
    NetnsDaemon.plan(ctx.daemon, @deployment_id, %{health: ["starting"], restarts_every_ms: 5})

    assert {:error, {:replacement_not_proven, _new, {:health, "starting"}}} =
             DockerEngine.deploy(spec(%{restarts_allowed: nil}))
  end
end
