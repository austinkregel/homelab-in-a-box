defmodule Homelab.Deployments.ReleaseFailedStepResumeTest do
  @moduledoc """
  A release resumed with a failed step rolls back; it never runs the step after it.

  The step's `:failed` is written before the rollback starts. If the rollback raises in
  between (the database refuses the write, here through a trigger), Oban runs the job
  again, and that run finds a release still `:provisioning` with a failed step in it.
  """

  # Not async: the handler registry is application env.
  use Homelab.DataCase, async: false

  import Homelab.Factory

  @moduletag :capture_log

  alias Homelab.Deployments.{ReleaseRunner, Releases}

  # Every step reports to the test. A `:backup_verify` step fails.
  defmodule FailingHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def run(step, _ctx) do
      send(Application.get_env(:homelab, :test_release_handler).pid, {:run, step.position})

      if step.type == :backup_verify,
        do: {:error, :told_to_fail},
        else: {:ok, %{"ran" => step.position}}
    end

    @impl true
    def compensate(step, _ctx) do
      send(Application.get_env(:homelab, :test_release_handler).pid, {:compensate, step.position})
      :ok
    end
  end

  setup do
    original_handlers = Application.fetch_env(:homelab, :release_step_handlers)
    Application.put_env(:homelab, :release_step_handlers, %{default: FailingHandler})
    Application.put_env(:homelab, :test_release_handler, %{pid: self()})

    on_exit(fn ->
      case original_handlers do
        {:ok, value} -> Application.put_env(:homelab, :release_step_handlers, value)
        :error -> Application.delete_env(:homelab, :release_step_handlers)
      end

      Application.delete_env(:homelab, :test_release_handler)
    end)

    :ok
  end

  # The job's owner: Oban retries a job under the same id, so its retry is the same owner.
  @owner "oban-job-1"

  defp plan(deployment, types) do
    {:ok, release} = Releases.plan_release(deployment, Enum.map(types, &%{type: &1}))
    release
  end

  # The database refuses the next write that would start a rollback.
  defp refuse_next_rollback_start do
    Repo.query!("CREATE SEQUENCE rollback_start_refusals")

    Repo.query!("""
    CREATE FUNCTION refuse_rollback_start() RETURNS trigger AS $$
    BEGIN
      IF NEW.status = 'rolling_back' AND nextval('rollback_start_refusals') <= 1 THEN
        RAISE EXCEPTION 'rollback start refused';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_rollback_start BEFORE UPDATE ON releases
    FOR EACH ROW EXECUTE FUNCTION refuse_rollback_start()
    """)
  end

  defp step_at(release_id, position) do
    Enum.find(Releases.get_release(release_id).steps, &(&1.position == position))
  end

  test "a retry after the rollback raised rolls the release back and runs no further step" do
    release = plan(insert(:deployment), [:network, :backup_verify, :publish_ingress])
    refuse_next_rollback_start()

    assert_raise Postgrex.Error, ~r/rollback start refused/, fn ->
      ReleaseRunner.run(release.id, owner: @owner)
    end

    assert_received {:run, 1}
    assert_received {:run, 2}
    assert step_at(release.id, 2).status == :failed
    assert Releases.get_release(release.id).status == :provisioning

    assert {:cancel, {:rolled_back, ":told_to_fail"}} =
             ReleaseRunner.run(release.id, owner: @owner)

    refute_received {:run, 3}
    assert_received {:compensate, 1}
    assert step_at(release.id, 1).status == :compensated
    assert step_at(release.id, 2).status == :failed
    assert step_at(release.id, 3).status == :pending

    settled = Releases.get_release(release.id)
    assert settled.status == :rolled_back
    assert settled.error_message == ":told_to_fail"
    assert settled.lease_owner == nil
  end

  test "a resumed release whose failed step is advisory carries on forward" do
    release = plan(insert(:deployment), [:network, :verify_public_url, :publish_ingress])
    {:ok, _} = Releases.transition_release(release, :provisioning, [:planning])
    {:ok, _} = Releases.transition_step(step_at(release.id, 1), :completed, [:pending])

    {:ok, _} =
      Releases.transition_step(step_at(release.id, 2), :failed, [:pending],
        reason: {"error", "not reachable yet"}
      )

    assert :ok = ReleaseRunner.run(release.id, owner: @owner)

    assert_received {:run, 3}
    refute_received {:compensate, _}
    assert Releases.get_release(release.id).status == :running
  end
end
