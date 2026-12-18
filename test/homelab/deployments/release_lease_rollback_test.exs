defmodule Homelab.Deployments.ReleaseLeaseRollbackTest do
  @moduledoc """
  The lease on the way back: what the runner does when it no longer holds the lease as
  it starts a rollback, and what the compensation walk leaves on the step it was on when
  its lease can no longer be held.

  The renewal failure is a real `Postgrex.Error`: a database trigger refuses the update.
  A lease another runner holds is written straight to the row.
  """

  # Not async: the handler registry and the lease timings are application env.
  use Homelab.DataCase, async: false

  import Homelab.Factory

  @moduletag :capture_log

  alias Homelab.Deployments.{Release, ReleaseRunner, Releases}

  # Every step reports to the test. A `:backup_verify` step blocks until the test tells it
  # how to end. A step whose type the test names in `:block_compensate` blocks inside its
  # compensation until the test lets it go.
  defmodule BlockingHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def run(step, _ctx) do
      send(config().pid, {:run, step.position, self()})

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
      send(config().pid, {:compensate, step.position, self()})

      if step.type == Map.get(config(), :block_compensate) do
        receive do
          :proceed -> :ok
        end
      else
        :ok
      end
    end

    defp config, do: Application.get_env(:homelab, :test_release_handler)
  end

  setup do
    original_handlers = Application.fetch_env(:homelab, :release_step_handlers)
    Application.put_env(:homelab, :release_step_handlers, %{default: BlockingHandler})
    Application.put_env(:homelab, :test_release_handler, %{pid: self()})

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

  @owner "rollback-owner"

  defp lease_timings(ttl_seconds, heartbeat_ms) do
    Application.put_env(:homelab, :release_lease_ttl_seconds, ttl_seconds)
    Application.put_env(:homelab, :release_lease_heartbeat_ms, heartbeat_ms)
  end

  defp block_compensation_of(type) do
    Application.put_env(:homelab, :test_release_handler, %{pid: self(), block_compensate: type})
  end

  defp plan(deployment, types) do
    {:ok, release} = Releases.plan_release(deployment, Enum.map(types, &%{type: &1}))
    release
  end

  # Starts the runner and waits until it is inside the blocking `:backup_verify` step.
  defp start_runner(release, blocking_position) do
    task = Task.async(fn -> ReleaseRunner.run(release.id, owner: @owner) end)

    for position <- 1..(blocking_position - 1)//1 do
      assert_receive {:run, ^position, _}, 1_000
    end

    assert_receive {:run, ^blocking_position, handler}, 1_000
    {task, handler}
  end

  # The database refuses the next update of this runner's lease, as it does when the
  # pool times out or the connection drops under the beat. A sequence counts it because
  # `nextval` is not undone with the refused statement.
  defp refuse_next_lease_renewal do
    Repo.query!("CREATE SEQUENCE lease_renewal_refusals")

    Repo.query!("""
    CREATE FUNCTION refuse_lease_renewal() RETURNS trigger AS $$
    BEGIN
      IF NEW.lease_owner = '#{@owner}' AND nextval('lease_renewal_refusals') <= 1 THEN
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

  describe "a rollback whose lease another runner holds" do
    test "is not started: the release and its completed steps are left to the holder" do
      # No beat fires while the step runs, so nothing but the rollback's own lease
      # check can notice the holder.
      lease_timings(120, 60_000)
      release = plan(insert(:deployment), [:network, :backup_verify, :publish_ingress])
      {task, handler} = start_runner(release, 2)

      hand_lease_to(release.id, "rival-runner")
      send(handler, :fail)

      assert {:cancel, {:lease_lost, "rival-runner"}} = Task.await(task, 5_000)

      after_loss = Releases.get_release(release.id)
      assert after_loss.status == :provisioning
      assert after_loss.error_message == nil
      assert after_loss.lease_owner == "rival-runner"
      assert step_at(release.id, 1).status == :completed
      refute_received {:compensate, _, _}
    end
  end

  describe "a compensation walk whose lease cannot be renewed" do
    test "fails the step it was compensating with the named reason" do
      lease_timings(1, 100)
      block_compensation_of(:network)
      release = plan(insert(:deployment), [:network, :backup_verify, :publish_ingress])
      {task, handler} = start_runner(release, 2)

      send(handler, :fail)
      assert_receive {:compensate, 1, compensator}, 2_000
      compensator_ref = Process.monitor(compensator)

      refuse_next_lease_renewal()

      assert_receive {:DOWN, ^compensator_ref, :process, ^compensator, :killed}, 2_000
      assert {:error, {:rollback_failed, reason}} = Task.await(task, 5_000)
      assert {:lease_renewal_failed, _} = reason

      stopped = step_at(release.id, 1)
      assert stopped.status == :compensation_failed
      assert stopped.reason_message =~ "lease_renewal_failed"
      assert stopped.reason_message =~ "lease renewal refused"

      settled = Releases.get_release(release.id)
      assert settled.status == :rollback_failed
      assert settled.lease_owner == nil
    end

    test "giving a set-aside stack back fails the step it was compensating with the named reason" do
      lease_timings(1, 100)
      block_compensation_of(:backup_verify)

      release =
        plan(insert(:deployment), [:set_aside_stack, :backup_verify, :remove_previous_stack])

      {task, handler} = start_runner(release, 2)

      # Superseded with its stack set aside: the runner gives the stack back once the
      # step it is in returns.
      assert {:ok, _} = Releases.supersede_release(Releases.get_release(release.id))
      send(handler, :proceed)

      assert_receive {:compensate, 2, compensator}, 2_000
      compensator_ref = Process.monitor(compensator)

      refuse_next_lease_renewal()

      assert_receive {:DOWN, ^compensator_ref, :process, ^compensator, :killed}, 2_000
      assert :ok = Task.await(task, 5_000)

      stopped = step_at(release.id, 2)
      assert stopped.status == :compensation_failed
      assert stopped.reason_message =~ "lease_renewal_failed"

      assert step_at(release.id, 1).status == :completed
      refute_received {:compensate, 1, _}
      assert Releases.get_release(release.id).status == :superseded
    end
  end

  describe "abandoning a release whose runner is rolling it back" do
    # Steps 1 and 2 complete, step 3 fails, and the walk compensates 2 and then 1.
    defp abandon_during_compensation_of(type) do
      lease_timings(120, 60_000)
      block_compensation_of(type)
      admin = insert(:user, role: :admin)

      release =
        plan(insert(:deployment), [:network, :publish_ingress, :backup_verify, :await_health])

      {task, handler} = start_runner(release, 3)
      send(handler, :fail)

      position = if type == :publish_ingress, do: 2, else: 1
      assert_receive {:compensate, ^position, compensator}, 2_000

      assert {:ok, abandoned} = Releases.abandon_release(Releases.get_release(release.id))
      assert abandoned.lease_owner == @owner

      send(compensator, :proceed)
      {release, admin, Task.await(task, 5_000)}
    end

    defp notification_titles(admin) do
      Enum.map(Homelab.Notifications.list_recent(admin.id, 10), & &1.title)
    end

    test "stops the walk after the current compensation" do
      {release, admin, result} = abandon_during_compensation_of(:publish_ingress)

      # The compensation in flight finished; the step the walk had not reached was left
      # exactly as it was.
      assert step_at(release.id, 2).status == :compensated
      assert step_at(release.id, 1).status == :completed
      refute_received {:compensate, 1, _}

      settled = Releases.get_release(release.id)
      assert settled.status == :failed
      assert settled.error_message =~ Releases.abandon_note()
      assert settled.lease_owner == nil
      refute "Release rolled back" in notification_titles(admin)
      assert result == :ok
    end

    test "during its last compensation is not reported rolled back" do
      {release, admin, result} = abandon_during_compensation_of(:network)

      refute "Release rolled back" in notification_titles(admin)
      assert step_at(release.id, 2).status == :compensated
      assert step_at(release.id, 1).status == :compensated

      settled = Releases.get_release(release.id)
      assert settled.status == :failed
      assert settled.lease_owner == nil
      assert result == :ok
    end
  end
end
