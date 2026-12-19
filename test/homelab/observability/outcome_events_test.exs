defmodule Homelab.Observability.OutcomeEventsTest do
  @moduledoc """
  The `:telemetry` events the alert rules in `observability/vmalert` count: one per
  release and per backup run that finished, carrying its outcome.
  """
  # Not async: a finished backup run writes to the notification feed, whose settings are
  # cached globally.
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Backups
  alias Homelab.Deployments.Releases

  setup do
    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:homelab, :release, :finished],
        [:homelab, :backup, :finished]
      ])

    on_exit(fn -> :telemetry.detach(ref) end)
    %{ref: ref}
  end

  describe "[:homelab, :release, :finished]" do
    setup do
      deployment = insert(:deployment)
      {:ok, release} = Releases.plan_release(deployment, [%{type: :network}])
      %{deployment: deployment, release: release}
    end

    test "fires once, with the outcome, when a release reaches a terminal status", %{
      ref: ref,
      deployment: deployment,
      release: release
    } do
      {:ok, provisioning} = Releases.transition_release(release, :provisioning, [:planning])
      refute_received {[:homelab, :release, :finished], ^ref, _, _}

      {:ok, _} = Releases.transition_release(provisioning, :failed, [:provisioning], error: "no")

      assert_received {[:homelab, :release, :finished], ^ref, %{count: 1}, metadata}

      assert metadata == %{
               status: :failed,
               release_id: release.id,
               deployment_id: deployment.id
             }
    end

    test "does not fire for a writer that lost the compare-and-set", %{ref: ref, release: release} do
      {:ok, _} = Releases.transition_release(release, :running, [:planning])
      assert_received {[:homelab, :release, :finished], ^ref, _, %{status: :running}}

      assert {:noop, _} = Releases.transition_release(release, :failed, [:planning])
      refute_received {[:homelab, :release, :finished], ^ref, _, _}
    end
  end

  describe "[:homelab, :backup, :finished]" do
    setup do
      deployment = insert(:deployment)

      %{
        deployment: deployment,
        job: insert(:backup_job, deployment: deployment, status: :running)
      }
    end

    test "fires with :completed when a run completes", %{ref: ref, job: job} do
      {:ok, _} = Backups.complete_backup(job, "snap_abc123", 1024)

      assert_received {[:homelab, :backup, :finished], ^ref, %{count: 1}, metadata}
      assert %{status: :completed, backup_job_id: id} = metadata
      assert id == job.id
    end

    test "fires with :failed when a run fails", %{ref: ref, job: job, deployment: deployment} do
      {:ok, _} = Backups.fail_backup(job, "Disk full")

      assert_received {[:homelab, :backup, :finished], ^ref, %{count: 1}, metadata}

      assert metadata == %{
               status: :failed,
               backup_job_id: job.id,
               deployment_id: deployment.id
             }
    end

    test "fires for each run interrupted by a restart", %{ref: ref, job: job} do
      start_supervised!({Task.Supervisor, name: Homelab.Backups.RunSupervisor})
      other = insert(:backup_job, deployment: insert(:deployment), status: :running)

      Backups.fail_interrupted_runs()

      # Each failure is announced from a task of its own, which must end before the test
      # does so that it does not write to a database connection already given back.
      for task <- Task.Supervisor.children(Homelab.Backups.RunSupervisor) do
        monitor = Process.monitor(task)
        assert_receive {:DOWN, ^monitor, :process, ^task, _}
      end

      ids =
        for _ <- 1..2 do
          assert_received {[:homelab, :backup, :finished], ^ref, _, %{status: :failed} = metadata}
          metadata.backup_job_id
        end

      assert Enum.sort(ids) == Enum.sort([job.id, other.id])
    end

    test "does not fire for a run that is only created", %{ref: ref, deployment: deployment} do
      {:ok, _} =
        Backups.create_backup_job(%{
          deployment_id: deployment.id,
          scheduled_at: DateTime.truncate(DateTime.utc_now(), :second)
        })

      refute_received {[:homelab, :backup, :finished], ^ref, _, _}
    end
  end
end
