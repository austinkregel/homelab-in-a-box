defmodule Homelab.Deployments.ReleaseLeaseHeartbeatTest do
  @moduledoc """
  What the release runner does when the heartbeat that holds its lease cannot.

  The lease is what keeps a second runner from re-running a step the first is still
  inside. A beat that fails, dies or finds the lease gone used to end where nothing was
  watching, the lease then lapsed mid-step, and the reconciler handed the release to a
  second runner while the first was still executing. These tests drive each of those
  failures for real: a renewal the database refuses (a trigger), a beat process killed,
  a lease another owner holds. They follow the beat through the repo's query telemetry,
  so nothing waits on a clock.
  """

  # Not async: the handler registry and the lease timings are application env.
  use Homelab.DataCase, async: false

  import Homelab.Factory

  @moduletag :capture_log

  alias Homelab.Deployments.{Release, ReleaseRunner, Releases}

  # Every step reports to the test. A `:backup_verify` step blocks until the test tells
  # it how to end, so the test decides what happens while it is in flight.
  defmodule BlockingHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def run(step, _ctx) do
      test = Application.get_env(:homelab, :test_release_handler).pid
      send(test, {:run, step.position, self()})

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
    Application.put_env(:homelab, :release_lease_ttl_seconds, 1)
    Application.put_env(:homelab, :release_lease_heartbeat_ms, 100)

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

  @owner "hb-owner"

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
    watch_beats(task.pid)
    assert_receive {:run, 1, _}, 1_000
    assert_receive {:run, 2, handler}, 1_000
    {task, handler}
  end

  # Sends `{:beat, pid, :ok | :error}` for every update of `releases` made by a process
  # `runner` started with its caller chain: the heartbeat. Repo telemetry runs in the
  # process that made the query, and reports a refused query with an error result.
  defp watch_beats(runner) do
    test = self()
    id = "release-lease-heartbeat-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:homelab, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if metadata.source == "releases" and match?([^runner | _], Process.get(:"$callers")),
          do: report_beat(test, metadata.result)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp report_beat(test, {:ok, %{command: :update}}), do: send(test, {:beat, self(), :ok})
  defp report_beat(test, {:error, _}), do: send(test, {:beat, self(), :error})
  defp report_beat(_test, _result), do: :ok

  # The database refuses the next `failures` updates of this runner's lease, as it does
  # when the pool times out or the connection drops under the beat. A sequence counts
  # them because `nextval` is not undone with the refused statement.
  defp refuse_lease_renewals(failures) do
    Repo.query!("CREATE SEQUENCE lease_renewal_refusals")

    Repo.query!("""
    CREATE FUNCTION refuse_lease_renewal() RETURNS trigger AS $$
    BEGIN
      IF NEW.lease_owner = '#{@owner}' AND nextval('lease_renewal_refusals') <= #{failures} THEN
        RAISE EXCEPTION 'lease renewal refused';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_lease_renewal BEFORE UPDATE ON releases
    FOR EACH ROW EXECUTE FUNCTION refuse_lease_renewal()
    """)
  end

  defp step_at(release_id, position) do
    Enum.find(Releases.get_release(release_id).steps, &(&1.position == position))
  end

  describe "a heartbeat that cannot renew" do
    test "a renewal the database refuses stops the step and fails it with a named reason" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)
      handler_ref = Process.monitor(handler)

      refuse_lease_renewals(1)

      # With a 1s TTL there is no time for a second try, so the first refusal is the
      # last renewal that could have landed before the lease ran out.
      assert_receive {:DOWN, ^handler_ref, :process, ^handler, :killed}, 2_000

      assert {:cancel, {:rolled_back, reason}} = Task.await(task, 5_000)
      assert reason =~ "lease_renewal_failed"
      assert reason =~ "lease renewal refused"

      failed = step_at(release.id, 2)
      assert failed.status == :failed
      assert failed.reason_message =~ "lease_renewal_failed"

      # The rollback a failed step gets: the step before it is compensated, and nothing
      # after it ran.
      assert_received {:compensate, 1}
      refute_received {:run, 3, _}
      assert Releases.get_release(release.id).status == :rolled_back
    end

    test "a refused renewal is retried while the lease still has time, and the step finishes" do
      Application.put_env(:homelab, :release_lease_ttl_seconds, 5)
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)

      refuse_lease_renewals(1)

      assert_receive {:beat, beat, :error}, 2_000
      # The same beat process renews on its next tick: it did not die on the refusal.
      assert_receive {:beat, ^beat, :ok}, 2_000

      send(handler, :proceed)
      assert :ok = Task.await(task, 5_000)

      assert Releases.get_release(release.id).status == :running
      assert step_at(release.id, 2).status == :completed
      refute_received {:compensate, _}
    end

    test "a heartbeat that dies stops the step and fails it with a named reason" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)
      handler_ref = Process.monitor(handler)

      assert_receive {:beat, beat, :ok}, 2_000
      Process.exit(beat, :kill)

      assert_receive {:DOWN, ^handler_ref, :process, ^handler, :killed}, 2_000

      assert {:cancel, {:rolled_back, reason}} = Task.await(task, 5_000)
      assert reason =~ "lease_heartbeat_down"
      assert step_at(release.id, 2).reason_message =~ "lease_heartbeat_down"
      assert_received {:compensate, 1}
    end
  end

  describe "a lease another runner holds" do
    test "stops the step and writes nothing to the release or the step" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)
      handler_ref = Process.monitor(handler)

      # Another runner holds a live lease: this one no longer owns the release, and the
      # holder has already put the step back to run it again itself.
      {1, _} =
        Release
        |> where([r], r.id == ^release.id)
        |> Repo.update_all(set: [lease_owner: "rival-runner"])

      assert_receive {:DOWN, ^handler_ref, :process, ^handler, :killed}, 2_000
      assert {:cancel, {:lease_lost, "rival-runner"}} = Task.await(task, 5_000)

      # The step and the release are the holder's now. Marking the step failed would mark
      # the holder's run of it failed, and compensating would undo the holder's work.
      assert step_at(release.id, 2).status == :running
      after_loss = Releases.get_release(release.id)
      assert after_loss.status == :provisioning
      assert after_loss.lease_owner == "rival-runner"
      refute_received {:compensate, _}
    end
  end

  describe "a release settled while its step is in flight" do
    test "abandoning it leaves the step to finish under its lease, which the runner then hands back" do
      deployment = insert(:deployment)
      release = plan(deployment)
      {task, handler} = start_runner(release)

      assert {:ok, abandoned} = Releases.abandon_release(Releases.get_release(release.id))
      assert abandoned.status == :failed
      assert abandoned.lease_owner == @owner

      # The step is still running, so the deployment's next release waits for it.
      {:ok, successor} = Releases.plan_release(deployment, [%{type: :network}])
      assert {:snooze, _} = ReleaseRunner.run(successor.id, owner: "successor")

      # And its beat still renews: abandoning stops nothing.
      assert_receive {:beat, _beat, :ok}, 2_000

      send(handler, :proceed)
      assert :ok = Task.await(task, 5_000)

      # It finished the step it was in and started no other.
      assert step_at(release.id, 2).status == :completed
      refute_received {:run, 3, _}
      refute_received {:compensate, _}

      settled = Releases.get_release(release.id)
      assert settled.status == :failed
      assert settled.lease_owner == nil

      assert :ok = ReleaseRunner.run(successor.id, owner: "successor")
      assert_received {:run, 1, _}
    end

    test "abandoning it and then the step failing undoes nothing" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)

      assert {:ok, _} = Releases.abandon_release(Releases.get_release(release.id))

      send(handler, :fail)
      assert :ok = Task.await(task, 5_000)

      refute_received {:compensate, _}
      assert step_at(release.id, 1).status == :completed
      assert step_at(release.id, 2).status == :failed

      settled = Releases.get_release(release.id)
      assert settled.status == :failed
      assert settled.error_message == Releases.abandon_note()
      assert settled.lease_owner == nil
    end

    test "superseding it and then the step failing undoes nothing" do
      release = plan(insert(:deployment))
      {task, handler} = start_runner(release)

      assert {:ok, _} = Releases.supersede_release(Releases.get_release(release.id))

      send(handler, :fail)
      assert :ok = Task.await(task, 5_000)

      refute_received {:compensate, _}
      assert step_at(release.id, 1).status == :completed

      settled = Releases.get_release(release.id)
      assert settled.status == :superseded
      assert settled.lease_owner == nil
    end
  end

  describe "abandon_release/2 and the lease" do
    test "leaves a live lease to the runner that holds it" do
      release = plan(insert(:deployment))
      {:ok, _} = Releases.acquire_lease(release, "live-runner", 120)

      assert {:ok, abandoned} = Releases.abandon_release(Releases.get_release(release.id))
      assert abandoned.lease_owner == "live-runner"
      refute release.id in Enum.map(Releases.list_resumable_releases(), & &1.id)
    end

    test "clears a lease that has already expired" do
      release = plan(insert(:deployment))
      {:ok, _} = Releases.acquire_lease(release, "dead-runner", -10)

      assert {:ok, abandoned} = Releases.abandon_release(Releases.get_release(release.id))
      assert abandoned.lease_owner == nil
      assert abandoned.lease_expires_at == nil
    end
  end
end
