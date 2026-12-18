defmodule Homelab.Deployments.ReleaseRollbackResumeVerdictTest do
  @moduledoc """
  A rollback resumed by another runner is settled by what every step recorded, not only
  by the compensations that runner made itself.

  A runner records a compensation's failure on its step, then settles the release
  `:rollback_failed`. It can lose its lease between the two writes, which leaves the
  release `:rolling_back` with a failed compensation on it. The runner that holds the
  lease then resumes the rollback, and the failed compensation is still a failed
  rollback: something the release did was not undone.

  The lease moves the way `release_lease_writes_test.exs` moves it: a database trigger
  hands it to the rival in the same transaction as the compensation's failure, so the
  settle is the runner's first write without it.
  """

  # Not async: the handler registry and the lease timings are application env.
  use HomelabWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  @moduletag :capture_log

  alias Homelab.Deployments.{Release, ReleaseRunner, Releases, ReleaseStep}
  alias Homelab.Repo

  # Every step reports to the test. A `:backup_verify` step fails, and a step whose type
  # the test names in `:fail_compensate` fails its compensation.
  defmodule ScriptedHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def run(step, _ctx) do
      send(config().pid, {:run, step.position})

      if step.type == :backup_verify,
        do: {:error, :told_to_fail},
        else: {:ok, %{"ran" => step.position}}
    end

    @impl true
    def compensate(step, _ctx) do
      send(config().pid, {:compensate, step.position})

      if step.type == Map.get(config(), :fail_compensate),
        do: {:error, :compensation_told_to_fail},
        else: :ok
    end

    defp config, do: Application.get_env(:homelab, :test_release_handler)
  end

  @owner "first-runner"
  @rival "rival-runner"

  # Steps 1 and 2 complete and step 3 fails, so the walk compensates 2 and then 1.
  @plan [:network, :publish_ingress, :backup_verify]

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    original_handlers = Application.fetch_env(:homelab, :release_step_handlers)
    Application.put_env(:homelab, :release_step_handlers, %{default: ScriptedHandler})

    Application.put_env(:homelab, :test_release_handler, %{
      pid: self(),
      fail_compensate: :publish_ingress
    })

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
    end)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    admin = insert(:user, role: :admin)
    deployment = insert(:deployment, status: :running, external_id: "container_rb")
    {:ok, release} = Releases.plan_release(deployment, Enum.map(@plan, &%{type: &1}))

    %{admin: admin, deployment: deployment, release: release}
  end

  # Hands the release's lease to the rival in the same transaction as the write that
  # records a compensation's failure.
  defp hand_lease_when_a_compensation_fails do
    Repo.query!("""
    CREATE FUNCTION hand_lease_to_rival() RETURNS trigger AS $$
    BEGIN
      IF OLD.status = 'compensating' AND NEW.status NOT IN ('compensated', 'completed') THEN
        UPDATE releases
        SET lease_owner = '#{@rival}', lease_expires_at = now() + interval '120 seconds'
        WHERE id = NEW.release_id;
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER hand_lease_to_rival AFTER UPDATE ON release_steps
    FOR EACH ROW EXECUTE FUNCTION hand_lease_to_rival()
    """)
  end

  defp step_at(release_id, position) do
    Enum.find(Releases.get_release(release_id).steps, &(&1.position == position))
  end

  defp notification_titles(admin) do
    admin.id |> Homelab.Notifications.list_recent(10) |> Enum.map(& &1.title)
  end

  defp open_tab(conn, deployment, tab) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=#{tab}")
    view
  end

  # The first runner records step 2's failed compensation and loses its lease before it
  # can settle the release.
  defp lose_the_lease_after_a_failed_compensation(release) do
    hand_lease_when_a_compensation_fails()

    assert {:cancel, {:lease_lost, @rival}} = ReleaseRunner.run(release.id, owner: @owner)
    assert_received {:compensate, 2}
    refute_received {:compensate, 1}

    left = Releases.get_release(release.id)
    assert left.status == :rolling_back
    assert left.lease_owner == @rival

    failed = step_at(release.id, 2)
    assert failed.status == :compensation_failed
    assert failed.reason_message == ":compensation_told_to_fail"
    assert step_at(release.id, 1).status == :completed
  end

  # A runner that died inside a compensation leaves its step `:compensating`. The runner
  # that resumes the rollback puts it back to `:completed` and compensates it again, so
  # the verdict is that compensation's.
  describe "a rollback resumed with a step left compensating by a runner that died" do
    setup %{release: release} do
      {1, _} =
        Release
        |> where([r], r.id == ^release.id)
        |> Repo.update_all(
          set: [
            status: :rolling_back,
            error_message: ":told_to_fail",
            lease_owner: "dead-runner",
            lease_expires_at: ~U[2020-01-01 00:00:00Z]
          ]
        )

      for {position, status} <- [{1, :completed}, {2, :compensating}, {3, :failed}] do
        {1, _} =
          ReleaseStep
          |> where([s], s.release_id == ^release.id and s.position == ^position)
          |> Repo.update_all(set: [status: status])
      end

      :ok
    end

    test "is a failed rollback when that step's compensation fails again",
         %{release: release} do
      assert {:error, {:rollback_failed, :compensation_told_to_fail}} =
               ReleaseRunner.run(release.id, owner: @owner)

      assert_received {:compensate, 2}
      refute_received {:compensate, 1}
      assert step_at(release.id, 2).status == :compensation_failed
      assert Releases.get_release(release.id).status == :rollback_failed
    end

    test "is rolled back when that step's compensation succeeds", %{release: release} do
      handler_config = Application.get_env(:homelab, :test_release_handler)

      Application.put_env(
        :homelab,
        :test_release_handler,
        Map.delete(handler_config, :fail_compensate)
      )

      assert {:cancel, {:rolled_back, ":told_to_fail"}} =
               ReleaseRunner.run(release.id, owner: @owner)

      assert_received {:compensate, 2}
      assert_received {:compensate, 1}
      assert step_at(release.id, 2).status == :compensated
      assert step_at(release.id, 1).status == :compensated
      assert Releases.get_release(release.id).status == :rolled_back
    end
  end

  describe "a rollback whose compensation failed, settled by the runner that recorded it" do
    test "is a failed rollback, and leaves the steps below the failure in place",
         %{release: release, admin: admin} do
      assert {:error, {:rollback_failed, :compensation_told_to_fail}} =
               ReleaseRunner.run(release.id, owner: @owner)

      assert_received {:compensate, 2}
      refute_received {:compensate, 1}
      assert step_at(release.id, 1).status == :completed
      assert step_at(release.id, 2).status == :compensation_failed
      assert step_at(release.id, 3).status == :failed

      settled = Releases.get_release(release.id)
      assert settled.status == :rollback_failed
      assert settled.error_message == ":compensation_told_to_fail"
      assert "Release rollback FAILED" in notification_titles(admin)
    end

    test "the overview says the deploy stopped at the step that failed, not the one that could not be undone",
         %{conn: conn, release: release, deployment: deployment} do
      ReleaseRunner.run(release.id, owner: @owner)

      view = open_tab(conn, deployment, "overview")

      assert has_element?(view, "#release-failure", ":told_to_fail")
      refute has_element?(view, "#release-failure", ":compensation_told_to_fail")
    end
  end

  describe "a rollback whose compensation failed, resumed by the runner holding the lease" do
    setup %{release: release} do
      lose_the_lease_after_a_failed_compensation(release)
      :ok
    end

    test "settles as a failed rollback, with the failed compensation's reason",
         %{release: release} do
      assert {:error, {:rollback_failed, ":compensation_told_to_fail"}} =
               ReleaseRunner.run(release.id, owner: @rival)

      settled = Releases.get_release(release.id)
      assert settled.status == :rollback_failed
      assert settled.error_message == ":compensation_told_to_fail"
      assert settled.lease_owner == nil
    end

    test "compensates no step below the failed one, as the run that recorded it would not",
         %{release: release} do
      ReleaseRunner.run(release.id, owner: @rival)

      refute_received {:compensate, _}
      assert step_at(release.id, 1).status == :completed
      assert step_at(release.id, 2).status == :compensation_failed
      assert step_at(release.id, 3).status == :failed
    end

    test "tells the admins the rollback failed, not that it rolled back",
         %{release: release, admin: admin} do
      ReleaseRunner.run(release.id, owner: @rival)

      titles = notification_titles(admin)
      assert "Release rollback FAILED" in titles
      refute "Release rolled back" in titles
    end

    test "the Releases tab shows a failed rollback and the step that could not be undone",
         %{conn: conn, release: release, deployment: deployment} do
      ReleaseRunner.run(release.id, owner: @rival)

      view = open_tab(conn, deployment, "releases")
      row = "#release-#{release.id}-row"
      undone = step_at(release.id, 2)

      assert has_element?(
               view,
               "#{row} .hl-item-status.hl-ink-error[aria-label='Rollback failed']"
             )

      assert has_element?(view, "#{row} .hl-item-sub", ":compensation_told_to_fail")
      refute has_element?(view, "#{row} .hl-item-status[aria-label='Rolled back']")

      assert has_element?(
               view,
               "#release-step-#{undone.id} .hl-icon.hl-ink-error.hero-arrow-uturn-left"
             )

      assert has_element?(view, "#release-step-#{undone.id} .hl-subtle", "Compensation failed")

      assert has_element?(
               view,
               "#release-step-#{undone.id} p.hl-step-note.hl-ink-error",
               ":compensation_told_to_fail"
             )
    end

    test "the overview says the deploy stopped at the step that failed",
         %{conn: conn, release: release, deployment: deployment} do
      ReleaseRunner.run(release.id, owner: @rival)

      view = open_tab(conn, deployment, "overview")

      assert has_element?(view, "#release-failure", ":told_to_fail")
      refute has_element?(view, "#release-failure", ":compensation_told_to_fail")
    end
  end
end
