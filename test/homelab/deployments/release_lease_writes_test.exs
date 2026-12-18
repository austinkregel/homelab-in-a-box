defmodule Homelab.Deployments.ReleaseLeaseWritesTest do
  @moduledoc """
  Every write a runner makes to a release or its steps is made only while it holds the
  release's lease. A runner that finds the lease gone records nothing and stands down.

  Another runner takes the lease in one of two ways here. Written straight to the row
  while a compensation is blocked, as `release_lease_step_result_test.exs` does for a
  forward step. Or, where nothing of the runner's is in flight between its lease check
  and its write, by a database trigger that hands the lease over in the same
  transaction as the write before it: the lease moves at the last moment it could.
  """

  # Not async: the handler registry and the lease timings are application env.
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  @moduletag :capture_log

  alias Homelab.Deployments.{LeaseLostError, Release, ReleaseRunner, Releases, ReleaseStep}
  alias Homelab.Deployments.ReleaseSteps.{EnsureIngressProxy, PublishDns}

  # Every step reports to the test. A `:backup_verify` step fails. A step whose type the
  # test names in `:block_compensate` blocks inside its compensation until the test lets
  # it go; one named in `:fail_compensate` fails its compensation.
  defmodule ScriptedHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def run(step, _ctx) do
      send(config().pid, {:run, step.position, self()})

      if step.type == :backup_verify,
        do: {:error, :told_to_fail},
        else: {:ok, %{"ran" => step.position}}
    end

    @impl true
    def compensate(step, _ctx) do
      send(config().pid, {:compensate, step.position, self()})

      cond do
        step.type == Map.get(config(), :block_compensate) ->
          receive do
            :proceed -> :ok
            :fail -> {:error, :compensation_told_to_fail}
          end

        step.type == Map.get(config(), :fail_compensate) ->
          {:error, :compensation_told_to_fail}

        true ->
          :ok
      end
    end

    defp config, do: Application.get_env(:homelab, :test_release_handler)
  end

  @owner "writes-owner"
  @rival "rival-runner"

  setup do
    original_handlers = Application.fetch_env(:homelab, :release_step_handlers)
    Application.put_env(:homelab, :release_step_handlers, %{default: ScriptedHandler})
    Application.put_env(:homelab, :test_release_handler, %{pid: self()})
    # No beat fires during a test, so nothing but the write itself can notice that the
    # lease has moved.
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
      Application.delete_env(:homelab, :ingress_proxy_ensurer)
    end)

    :ok
  end

  defp handler_config(config) do
    Application.put_env(:homelab, :test_release_handler, Map.put(config, :pid, self()))
  end

  defp plan(deployment, types) do
    {:ok, release} = Releases.plan_release(deployment, Enum.map(types, &%{type: &1}))
    release
  end

  defp run_async(release), do: Task.async(fn -> ReleaseRunner.run(release.id, owner: @owner) end)

  defp hand_lease_to(release_id, holder) do
    expires = DateTime.add(DateTime.utc_now(), 120, :second) |> DateTime.truncate(:second)

    {1, _} =
      Release
      |> where([r], r.id == ^release_id)
      |> Repo.update_all(set: [lease_owner: holder, lease_expires_at: expires])
  end

  # Hands the release's lease to the rival in the same transaction as the update of
  # `table` that satisfies `condition` (SQL over OLD and NEW), so the write that follows
  # it is the runner's first without the lease.
  defp hand_lease_after_update(table, condition) do
    release_id = if table == "releases", do: "NEW.id", else: "NEW.release_id"

    Repo.query!("""
    CREATE FUNCTION hand_lease_to_rival() RETURNS trigger AS $$
    BEGIN
      IF #{condition} THEN
        UPDATE releases
        SET lease_owner = '#{@rival}', lease_expires_at = now() + interval '120 seconds'
        WHERE id = #{release_id};
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER hand_lease_to_rival AFTER UPDATE ON #{table}
    FOR EACH ROW EXECUTE FUNCTION hand_lease_to_rival()
    """)
  end

  # The update in which this runner takes a lease it did not hold.
  defp hand_lease_after_taking_it do
    hand_lease_after_update(
      "releases",
      "NEW.lease_owner = '#{@owner}' AND OLD.lease_owner IS DISTINCT FROM '#{@owner}'"
    )
  end

  defp step_at(release_id, position) do
    Enum.find(Releases.get_release(release_id).steps, &(&1.position == position))
  end

  defp put_step_status(release_id, position, status) do
    {1, _} =
      ReleaseStep
      |> where([s], s.release_id == ^release_id and s.position == ^position)
      |> Repo.update_all(set: [status: status])
  end

  defp assert_left_to_rival(release_id, status) do
    after_loss = Releases.get_release(release_id)
    assert after_loss.status == status
    assert after_loss.lease_owner == @rival
    after_loss
  end

  # The runner's heartbeat: the process it started with its own caller chain that is
  # waiting between beats.
  defp heartbeat_of(runner) do
    Enum.find(Process.list(), fn pid ->
      with {:current_function, {ReleaseRunner, :heartbeat_loop, 1}} <-
             Process.info(pid, :current_function),
           {:dictionary, dictionary} <- Process.info(pid, :dictionary) do
        match?([^runner | _], Keyword.get(dictionary, :"$callers"))
      else
        _ -> false
      end
    end)
  end

  # Steps 1 and 2 complete and step 3 fails, so the walk compensates 2 and then 1.
  @rolled_back_plan [:network, :publish_ingress, :backup_verify]

  describe "a compensation walk whose lease another runner takes" do
    test "a compensation that succeeds records nothing and compensates no further step" do
      handler_config(%{block_compensate: :publish_ingress})
      release = plan(insert(:deployment), @rolled_back_plan)
      task = run_async(release)

      assert_receive {:compensate, 2, compensator}, 2_000
      hand_lease_to(release.id, @rival)
      send(compensator, :proceed)

      assert {:cancel, {:lease_lost, @rival}} = Task.await(task, 5_000)
      assert step_at(release.id, 2).status == :compensating
      assert step_at(release.id, 1).status == :completed
      refute_received {:compensate, 1, _}
      assert_left_to_rival(release.id, :rolling_back)
    end

    test "a compensation that fails records nothing and the rollback is not settled" do
      handler_config(%{block_compensate: :publish_ingress})
      release = plan(insert(:deployment), @rolled_back_plan)
      task = run_async(release)

      assert_receive {:compensate, 2, compensator}, 2_000
      hand_lease_to(release.id, @rival)
      send(compensator, :fail)

      assert {:cancel, {:lease_lost, @rival}} = Task.await(task, 5_000)

      in_flight = step_at(release.id, 2)
      assert in_flight.status == :compensating
      assert in_flight.reason_message == nil
      refute_received {:compensate, 1, _}
      assert_left_to_rival(release.id, :rolling_back)
    end

    test "the next compensation is not started" do
      hand_lease_after_update("release_steps", "NEW.status = 'compensated' AND NEW.position = 2")
      release = plan(insert(:deployment), @rolled_back_plan)

      assert {:cancel, {:lease_lost, @rival}} =
               ReleaseRunner.run(release.id, owner: @owner)

      assert step_at(release.id, 2).status == :compensated
      assert step_at(release.id, 1).status == :completed
      refute_received {:compensate, 1, _}
      assert_left_to_rival(release.id, :rolling_back)
    end

    test "a walk stopped by its heartbeat going down does not fail the step it stopped" do
      handler_config(%{block_compensate: :publish_ingress})
      release = plan(insert(:deployment), @rolled_back_plan)
      task = run_async(release)

      assert_receive {:compensate, 2, compensator}, 2_000
      compensator_ref = Process.monitor(compensator)
      beat = heartbeat_of(task.pid)
      assert is_pid(beat)

      hand_lease_to(release.id, @rival)
      Process.exit(beat, :kill)

      assert_receive {:DOWN, ^compensator_ref, :process, ^compensator, :killed}, 2_000
      assert {:cancel, {:lease_lost, @rival}} = Task.await(task, 5_000)

      stopped = step_at(release.id, 2)
      assert stopped.status == :compensating
      assert stopped.reason_message == nil
      assert_left_to_rival(release.id, :rolling_back)
    end
  end

  describe "a release status written after another runner took the lease" do
    test "a release whose last step completed is not marked running" do
      hand_lease_after_update("release_steps", "NEW.status = 'completed' AND NEW.position = 2")
      release = plan(insert(:deployment), [:network, :publish_ingress])

      assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)

      assert step_at(release.id, 2).status == :completed
      assert_left_to_rival(release.id, :provisioning)
    end

    test "a release is not started" do
      hand_lease_after_taking_it()
      release = plan(insert(:deployment), [:network])

      assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)

      refute_received {:run, _, _}
      assert step_at(release.id, 1).status == :pending
      assert_left_to_rival(release.id, :planning)
    end

    test "a failed step does not start a rollback" do
      hand_lease_after_update(
        "releases",
        "NEW.lease_owner = '#{@owner}' AND EXISTS " <>
          "(SELECT 1 FROM release_steps WHERE release_id = NEW.id AND status = 'failed')"
      )

      release = plan(insert(:deployment), [:network, :backup_verify])

      assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)

      assert step_at(release.id, 2).status == :failed
      assert step_at(release.id, 1).status == :completed
      refute_received {:compensate, _, _}
      assert assert_left_to_rival(release.id, :provisioning).error_message == nil
    end

    test "a rollback whose last compensation succeeded is not marked rolled back" do
      hand_lease_after_update("release_steps", "NEW.status = 'compensated' AND NEW.position = 1")
      release = plan(insert(:deployment), [:network, :backup_verify])

      assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)

      assert step_at(release.id, 1).status == :compensated
      assert_left_to_rival(release.id, :rolling_back)
    end

    test "a rollback whose compensation failed is not marked as a failed rollback" do
      handler_config(%{fail_compensate: :network})

      hand_lease_after_update(
        "release_steps",
        "NEW.status = 'compensation_failed' AND OLD.status = 'compensating'"
      )

      release = plan(insert(:deployment), [:network, :backup_verify])

      assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)

      assert step_at(release.id, 1).status == :compensation_failed
      assert assert_left_to_rival(release.id, :rolling_back).error_message == ":told_to_fail"
    end
  end

  describe "a resumed release whose lease another runner took as it was resumed" do
    # The run that left these steps in flight is gone and its lease ran out.
    defp left_in_flight(status, step_status) do
      release = plan(insert(:deployment), [:network, :backup_verify])

      {1, _} =
        Release
        |> where([r], r.id == ^release.id)
        |> Repo.update_all(
          set: [
            status: status,
            lease_owner: "dead-runner",
            lease_expires_at: ~U[2020-01-01 00:00:00Z]
          ]
        )

      put_step_status(release.id, 1, :completed)
      put_step_status(release.id, 2, step_status)
      release
    end

    test "a step left running is not put back to run again" do
      release = left_in_flight(:provisioning, :running)
      hand_lease_after_taking_it()

      assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)

      assert step_at(release.id, 2).status == :running
      refute_received {:run, _, _}
      assert_left_to_rival(release.id, :provisioning)
    end

    test "a step left compensating is not put back to be compensated again" do
      release = left_in_flight(:rolling_back, :compensating)
      hand_lease_after_taking_it()

      assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)

      assert step_at(release.id, 2).status == :compensating
      refute_received {:compensate, _, _}
      assert_left_to_rival(release.id, :rolling_back)
    end
  end

  describe "a step's mid-step record, written after another runner took the lease" do
    setup :set_mox_global
    setup :verify_on_exit!

    defp routed_deployment(fqdn) do
      template =
        insert(:app_template, required_env: [], default_env: %{}, volumes: [], ports: [])

      insert(:deployment, app_template: template, domain: fqdn, external_id: nil)
    end

    # A release of one step, run by its real handler.
    defp plan_real_step(type, handler, deployment) do
      Application.put_env(:homelab, :release_step_handlers, %{
        :default => ScriptedHandler,
        type => handler
      })

      plan(deployment, [type])
    end

    test "a step's note is not written" do
      test = self()
      deployment = routed_deployment("noted.example.test")
      release = plan_real_step(:ensure_ingress_proxy, EnsureIngressProxy, deployment)

      # Another runner takes the lease while the proxy is being ensured, and the proxy
      # turns out to be unavailable: the step notes that on its row.
      Application.put_env(:homelab, :ingress_proxy_ensurer, fn ->
        send(test, :ensuring)
        hand_lease_to(release.id, @rival)
        {:error, :dns_token_missing}
      end)

      assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)
      assert_received :ensuring

      in_flight = step_at(release.id, 1)
      assert in_flight.status == :running
      assert in_flight.reason_type == nil
      assert in_flight.reason_message == nil
      assert_left_to_rival(release.id, :provisioning)
    end

    test "a step's handle is not written" do
      deployment = routed_deployment("handle.example.test")
      release = plan_real_step(:publish_dns, PublishDns, deployment)

      # Another runner takes the lease while the A record is being written: the step
      # records the record ids on its row as soon as they are known.
      stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)

      stub(Homelab.Mocks.DnsProvider, :create_record, fn _zone, _record ->
        hand_lease_to(release.id, @rival)
        {:ok, %{id: "rec"}}
      end)

      stub(Homelab.Mocks.DnsProvider, :update_record, fn _zone, _id, _record ->
        {:ok, %{id: "rec"}}
      end)

      assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)

      in_flight = step_at(release.id, 1)
      assert in_flight.status == :running
      assert in_flight.resource_handle in [nil, %{}]
      assert_left_to_rival(release.id, :provisioning)
    end
  end

  describe "transition_release/4 with :lease" do
    setup do
      %{release: plan(insert(:deployment), [:network])}
    end

    test "applies the transition for the runner that holds the lease", %{release: release} do
      {:ok, _} = Releases.acquire_lease(release, @owner, 120)

      assert {:ok, provisioning} =
               Releases.transition_release(release, :provisioning, [:planning], lease: @owner)

      assert provisioning.status == :provisioning
    end

    test "refuses it, and names the holder, when another runner holds the lease",
         %{release: release} do
      {:ok, _} = Releases.acquire_lease(release, @rival, 120)

      assert {:lease_lost, @rival} =
               Releases.transition_release(release, :provisioning, [:planning], lease: @owner)

      assert Releases.get_release(release.id).status == :planning
    end

    test "refuses it when no runner holds the lease", %{release: release} do
      assert {:lease_lost, nil} =
               Releases.transition_release(release, :provisioning, [:planning], lease: @owner)

      assert Releases.get_release(release.id).status == :planning
    end

    test "is still a compare-and-set for the lease holder", %{release: release} do
      {:ok, _} = Releases.acquire_lease(release, @owner, 120)

      assert {:noop, unchanged} =
               Releases.transition_release(release, :rolled_back, [:rolling_back], lease: @owner)

      assert unchanged.status == :planning
    end

    test "raises on a lease with no owner named", %{release: release} do
      assert_raise ArgumentError, ~r/needs the lease's owner/, fn ->
        Releases.transition_release(release, :provisioning, [:planning], lease: nil)
      end
    end
  end

  describe "a mid-step write with :lease" do
    setup do
      release = plan(insert(:deployment), [:network])
      %{release: release, step: step_at(release.id, 1)}
    end

    test "is made for the runner that holds the lease", %{release: release, step: step} do
      {:ok, _} = Releases.acquire_lease(release, @owner, 120)

      assert %{"id" => "a"} = Releases.record_step_handle(step, %{"id" => "a"}, lease: @owner)
      assert :ok = Releases.record_step_note(step, "waiting", lease: @owner)

      written = step_at(release.id, 1)
      assert written.resource_handle == %{"id" => "a"}
      assert written.reason_message == "waiting"
    end

    test "raises, naming the holder, and writes nothing once another runner holds the lease",
         %{release: release, step: step} do
      {:ok, _} = Releases.acquire_lease(release, @rival, 120)

      assert %LeaseLostError{holder: @rival} =
               assert_raise(LeaseLostError, fn ->
                 Releases.record_step_handle(step, %{"id" => "a"}, lease: @owner)
               end)

      assert_raise LeaseLostError, fn ->
        Releases.record_step_note(step, "waiting", lease: @owner)
      end

      untouched = step_at(release.id, 1)
      assert untouched.resource_handle in [nil, %{}]
      assert untouched.reason_message == nil
    end

    test "raises for a persisted step when the context names no lease owner",
         %{step: step} do
      assert_raise ArgumentError, ~r/needs the lease's owner/, fn ->
        Releases.record_step_handle(step, %{"id" => "a"}, lease: nil)
      end
    end

    test "is a no-op for a step that was never persisted" do
      assert %{"id" => "a"} =
               Releases.record_step_handle(%ReleaseStep{}, %{"id" => "a"}, lease: nil)

      assert :ok = Releases.record_step_note(%ReleaseStep{}, "waiting", lease: nil)
    end
  end
end
