defmodule Homelab.Deployments.ReleaseSteps.AwaitHealthUpWindowTest do
  @moduledoc """
  When a workload without a healthcheck counts as up (`AwaitHealth.up?/3`): running, with
  no restart, `AwaitHealth.stable_ms/0` after it started. Each look is given its own
  `now`, so the window is the production 10 seconds without waiting for it.
  """
  use ExUnit.Case, async: false

  alias Homelab.Deployments.ReleaseSteps.AwaitHealth

  @started ~U[2026-12-18 12:00:00.000000Z]

  setup do
    previous = Application.fetch_env(:homelab, :await_health_stable_ms)
    Application.delete_env(:homelab, :await_health_stable_ms)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:homelab, :await_health_stable_ms, value)
        :error -> Application.delete_env(:homelab, :await_health_stable_ms)
      end
    end)
  end

  defp at(seconds), do: DateTime.add(@started, seconds, :second)

  defp running(runs, started_at \\ @started),
    do: %{state: :running, runs: runs, started_at: started_at}

  test "the window is 10 seconds unless configured" do
    assert AwaitHealth.stable_ms() == 10_000
  end

  test "a container running for 10 seconds with no restart is up" do
    assert {:waiting, seen} = AwaitHealth.up?(running([:run1]), nil, at(0))
    assert {:waiting, ^seen} = AwaitHealth.up?(running([:run1]), seen, at(5))
    assert :ready = AwaitHealth.up?(running([:run1]), seen, at(10))
  end

  test "a container seen running for the first time 10 seconds after it started is up" do
    assert :ready = AwaitHealth.up?(running([:run1]), nil, at(10))
  end

  test "a container that exits 2 seconds after it started is not up, and that is final" do
    assert {:waiting, seen} = AwaitHealth.up?(running([:run1]), nil, at(1))

    assert {:stopped, :stopped} =
             AwaitHealth.up?(%{state: :stopped, runs: [], started_at: nil}, seen, at(2))
  end

  test "a container that restarts is not up, even once it has run 10 seconds since" do
    assert {:waiting, seen} = AwaitHealth.up?(running([:run1]), nil, at(1))
    assert :restarted = AwaitHealth.up?(running([:run2], at(2)), seen, at(12))
  end

  test "a container the daemon is restarting, with no start time, is not up" do
    assert {:waiting, _seen} = AwaitHealth.up?(running([:run1], nil), nil, at(60))
  end

  test "a container not yet running is waited for" do
    assert {:waiting, nil} =
             AwaitHealth.up?(%{state: :pending, runs: [], started_at: nil}, nil, at(0))
  end

  test "a run that joins the ones seen is waited for, and one that ends is a restart" do
    assert {:waiting, [:a]} = AwaitHealth.up?(running([:a]), nil, at(1))
    assert {:waiting, [:a, :b]} = AwaitHealth.up?(running([:a, :b], at(5)), [:a], at(11))
    assert :ready = AwaitHealth.up?(running([:a, :b], at(5)), [:a, :b], at(15))
    assert :restarted = AwaitHealth.up?(running([:a, :c], at(5)), [:a, :b], at(15))
  end

  test "a shorter window is the configured one" do
    Application.put_env(:homelab, :await_health_stable_ms, 2_000)

    assert {:waiting, seen} = AwaitHealth.up?(running([:run1]), nil, at(1))
    assert :ready = AwaitHealth.up?(running([:run1]), seen, at(2))
  end
end
