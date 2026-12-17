defmodule Homelab.Deployments.ReleaseLeaseStepResultTest do
  @moduledoc """
  A step's result is recorded only by the runner that holds the release's lease.

  A step can return after another runner has taken the lease: no beat has run since, so
  nothing stopped it. That runner has already put the step back and is running it again,
  so a `:completed` or `:failed` written now would land on the holder's run. The lease is
  handed to the other runner by writing the row, while the step is blocked, and no beat
  fires during the test.
  """

  # Not async: the handler registry and the lease timings are application env.
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory

  @moduletag :capture_log

  alias Homelab.Deployments.{Release, ReleaseRunner, Releases}

  # Every step reports to the test. A `:backup_verify` step blocks until the test tells
  # it how to end.
  defmodule BlockingHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def run(step, _ctx) do
      send(
        Application.get_env(:homelab, :test_release_handler).pid,
        {:run, step.position, self()}
      )

      if step.type == :backup_verify do
        receive do
          :proceed -> {:ok, %{"ran" => step.position}}
          :fail -> {:error, :told_to_fail}
        end
      else
        {:ok, %{"ran" => step.position}}
      end
    end

    @impl true
    def compensate(step, _ctx) do
      send(Application.get_env(:homelab, :test_release_handler).pid, {:compensate, step.position})
      :ok
    end
  end

  setup do
    original_handlers = Application.fetch_env(:homelab, :release_step_handlers)
    Application.put_env(:homelab, :release_step_handlers, %{default: BlockingHandler})
    Application.put_env(:homelab, :test_release_handler, %{pid: self()})
    # No beat fires while the step is blocked, so nothing but the write itself can notice
    # that the lease has moved.
    Application.put_env(:homelab, :release_lease_ttl_seconds, 120)
    Application.put_env(:homelab, :release_lease_heartbeat_ms, 60_000)

    on_exit(fn ->
      case original_handlers do
        {:ok, value} -> Application.put_env(:homelab, :release_step_handlers, value)
        :error -> Application.delete_env(:homelab, :release_step_handlers)
      end

      Application.delete_env(:homelab, :test_release_handler)
      Application.delete_env(:homelab, :release_lease_ttl_seconds)
      Application.delete_env(:homelab, :release_lease_heartbeat_ms)
    end)

    :ok
  end

  @owner "step-result-owner"

  defp plan(deployment) do
    {:ok, release} =
      Releases.plan_release(deployment, [
        %{type: :network},
        %{type: :backup_verify},
        %{type: :publish_ingress}
      ])

    release
  end

  defp start_runner(release) do
    task = Task.async(fn -> ReleaseRunner.run(release.id, owner: @owner) end)
    assert_receive {:run, 1, _}, 1_000
    assert_receive {:run, 2, handler}, 1_000
    {task, handler}
  end

  defp hand_lease_to(release_id, holder) do
    expires = DateTime.add(DateTime.utc_now(), 120, :second) |> DateTime.truncate(:second)

    {1, _} =
      Release
      |> where([r], r.id == ^release_id)
      |> Repo.update_all(set: [lease_owner: holder, lease_expires_at: expires])
  end

  defp step_at(release_id, position) do
    Enum.find(Releases.get_release(release_id).steps, &(&1.position == position))
  end

  defp assert_left_to_holder(release, holder) do
    in_flight = step_at(release.id, 2)
    assert in_flight.status == :running
    assert in_flight.reason_message == nil
    assert in_flight.resource_handle in [nil, %{}]

    after_loss = Releases.get_release(release.id)
    assert after_loss.status == :provisioning
    assert after_loss.error_message == nil
    assert after_loss.lease_owner == holder

    refute_received {:run, 3, _}
    refute_received {:compensate, _}
  end

  describe "a step that returns after another runner has taken the lease" do
    test "a step that succeeded records nothing and the runner stands down" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)

      hand_lease_to(release.id, "rival-runner")
      send(handler, :proceed)

      assert {:cancel, {:lease_lost, "rival-runner"}} = Task.await(task, 5_000)
      assert_left_to_holder(release, "rival-runner")
    end

    test "a step that failed records nothing and nothing is rolled back" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)

      hand_lease_to(release.id, "rival-runner")
      send(handler, :fail)

      assert {:cancel, {:lease_lost, "rival-runner"}} = Task.await(task, 5_000)
      assert_left_to_holder(release, "rival-runner")
    end

    test "a release abandoned once its lease ran out records nothing for the step" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)

      # The lease ran out and abandoning cleared it, so no runner holds it.
      {1, _} =
        Release
        |> where([r], r.id == ^release.id)
        |> Repo.update_all(set: [lease_expires_at: ~U[2020-01-01 00:00:00Z]])

      assert {:ok, abandoned} = Releases.abandon_release(Releases.get_release(release.id))
      assert abandoned.lease_owner == nil

      send(handler, :proceed)

      assert {:cancel, {:lease_lost, nil}} = Task.await(task, 5_000)
      assert step_at(release.id, 2).status == :running
      assert Releases.get_release(release.id).status == :failed
      refute_received {:run, 3, _}
      refute_received {:compensate, _}
    end
  end

  describe "a runner standing down from a release settled under its step" do
    # The stand-down is logged at `:info`, below the test config's level.
    setup do
      Logger.put_module_level(ReleaseRunner, :info)
      on_exit(fn -> Logger.delete_module_level(ReleaseRunner) end)
    end

    test "says the release was abandoned when it was" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)
      assert {:ok, _} = Releases.abandon_release(Releases.get_release(release.id))

      log =
        capture_log(fn ->
          send(handler, :proceed)
          assert :ok = Task.await(task, 5_000)
        end)

      assert log =~ "stood down as failed; it was abandoned"
      refute log =~ "the release that replaced it"
    end

    test "says a release replaced it when it was superseded" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)
      assert {:ok, _} = Releases.supersede_release(Releases.get_release(release.id))

      log =
        capture_log(fn ->
          send(handler, :proceed)
          assert :ok = Task.await(task, 5_000)
        end)

      assert log =~
               "stood down as superseded; leaving its work in place for the release " <>
                 "that replaced it"
    end
  end

  describe "transition_step/4 with :lease" do
    setup do
      release = plan(insert(:deployment))
      %{release: release, step: step_at(release.id, 1)}
    end

    test "applies the transition for the runner that holds the lease",
         %{release: release} = ctx do
      {:ok, _} = Releases.acquire_lease(release, @owner, 120)

      assert {:ok, running} =
               Releases.transition_step(ctx.step, :running, [:pending], lease: @owner)

      assert running.status == :running
    end

    test "refuses it, and names the holder, when another runner holds the lease",
         %{release: release} = ctx do
      {:ok, _} = Releases.acquire_lease(release, "rival-runner", 120)

      assert {:lease_lost, "rival-runner"} =
               Releases.transition_step(ctx.step, :running, [:pending], lease: @owner)

      assert step_at(release.id, 1).status == :pending
    end

    test "refuses it when no runner holds the lease", %{release: release} = ctx do
      assert {:lease_lost, nil} =
               Releases.transition_step(ctx.step, :running, [:pending], lease: @owner)

      assert step_at(release.id, 1).status == :pending
    end

    test "is still a compare-and-set for the lease holder", %{release: release} = ctx do
      {:ok, _} = Releases.acquire_lease(release, @owner, 120)

      assert {:noop, step} =
               Releases.transition_step(ctx.step, :completed, [:running], lease: @owner)

      assert step.status == :pending
    end
  end
end
