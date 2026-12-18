defmodule Homelab.Orchestrators.DockerEngineReplaceUpWindowTest do
  @moduledoc """
  Redeploying a single container without a healthcheck over a running one. The
  replacement counts as up once it has run `AwaitHealth.stable_ms/0` since it started,
  with no restart; until then the previous container is kept.

  The real `DockerEngine` runs against `Homelab.Test.NetnsDaemon`, which exits or
  restarts a new container the planned time after it starts. The window here is 400ms,
  so an exit or restart 100ms after the start is inside it, as one 2 seconds after the
  start is inside the production 10 seconds.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox

  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Test.NetnsDaemon

  setup :set_mox_global
  setup :verify_on_exit!

  @deployment_id "42"
  @window_ms 400

  setup do
    previous =
      for key <- [
            :docker_client,
            :await_health_interval_ms,
            :await_health_timeout_ms,
            :await_health_stable_ms
          ],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 5)
    Application.put_env(:homelab, :await_health_timeout_ms, 5_000)
    Application.put_env(:homelab, :await_health_stable_ms, @window_ms)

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

    # The container the redeploy replaces, running.
    assert {:ok, old} = DockerEngine.deploy(spec())
    assert [%{id: ^old, state: "running"}] = NetnsDaemon.containers(daemon)

    %{daemon: daemon, old: old}
  end

  defp spec do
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
      health_check: nil
    }
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - started}
  end

  defp assert_previous_running(ctx) do
    assert [%{id: old, name: "myapp", state: "running"}] = NetnsDaemon.containers(ctx.daemon)
    assert old == ctx.old
    assert NetnsDaemon.overlap(ctx.daemon) == []
  end

  test "a replacement that exits inside the window is not up, and the previous one runs",
       ctx do
    NetnsDaemon.plan(ctx.daemon, @deployment_id, %{exits_after_ms: 100})

    {result, took_ms} = timed(fn -> DockerEngine.deploy(spec()) end)

    assert {:error, {:replacement_not_proven, new, {:exited, "exited", 1}}} = result
    assert new != ctx.old
    assert took_ms < @window_ms, "the exit was found #{took_ms}ms in, not at once"
    assert_previous_running(ctx)
  end

  test "a replacement that restarts inside the window is not up, and the previous one runs",
       ctx do
    NetnsDaemon.plan(ctx.daemon, @deployment_id, %{restarts_after_ms: 100})

    {result, took_ms} = timed(fn -> DockerEngine.deploy(spec()) end)

    assert {:error, {:replacement_not_proven, new, {:restarted, 1}}} = result
    assert new != ctx.old
    assert took_ms < @window_ms, "the restart was found #{took_ms}ms in, not at once"
    assert_previous_running(ctx)
  end

  test "a replacement that runs through the window replaces the previous one", ctx do
    {result, took_ms} = timed(fn -> DockerEngine.deploy(spec()) end)

    assert {:ok, new} = result
    assert new != ctx.old
    assert took_ms >= @window_ms, "the replacement counted as up #{took_ms}ms after it started"
    assert [%{id: ^new, name: "myapp", state: "running"}] = NetnsDaemon.containers(ctx.daemon)
    assert NetnsDaemon.overlap(ctx.daemon) == []
  end
end
