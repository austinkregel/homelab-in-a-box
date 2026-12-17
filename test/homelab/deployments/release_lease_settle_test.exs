defmodule Homelab.Deployments.ReleaseLeaseSettleTest do
  @moduledoc """
  A release that has settled hands its lease back.

  `ReleaseRunner.run/2` refuses to start a release while any other release for the same
  deployment holds a live lease (`Releases.deployment_leased_elsewhere?/2`). A settled
  release that kept its lease therefore held the deployment's next release in a snooze
  loop until the TTL ran out, for every way a runner settles one: succeeded, rolled
  back, or with a failed rollback.
  """
  use Homelab.DataCase, async: false

  # Most cases fail a release on purpose; the runner logs the rollback.
  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases}

  defmodule ScriptedHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def run(step, _ctx) do
      if step.position == cfg()[:fail_at],
        do: {:error, {:boom, step.position}},
        else: {:ok, %{"ran" => step.position}}
    end

    @impl true
    def compensate(step, _ctx) do
      if cfg()[:compensation_fails],
        do: {:error, {:compensation_boom, step.position}},
        else: :ok
    end

    defp cfg, do: Application.get_env(:homelab, :lease_settle_test_handler, %{})
  end

  defp script_handlers(cfg) do
    original = Application.fetch_env(:homelab, :release_step_handlers)
    Application.put_env(:homelab, :release_step_handlers, %{default: ScriptedHandler})
    Application.put_env(:homelab, :lease_settle_test_handler, cfg)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:homelab, :release_step_handlers, value)
        :error -> Application.delete_env(:homelab, :release_step_handlers)
      end

      Application.delete_env(:homelab, :lease_settle_test_handler)
    end)
  end

  defp plan(deployment) do
    {:ok, release} =
      Releases.plan_release(deployment, [
        %{type: :network},
        %{type: :app_container},
        %{type: :publish_ingress}
      ])

    release
  end

  defp assert_lease_released(release_id) do
    release = Releases.get_release(release_id)
    assert is_nil(release.lease_owner)
    assert is_nil(release.lease_expires_at)
  end

  # The release settled as `status`, the deployment's next release runs straight away on
  # a different runner, and the settled release holds no lease.
  defp assert_handed_over(release, deployment, status) do
    assert Releases.get_release(release.id).status == status

    script_handlers(%{})
    successor = plan(deployment)

    assert :ok = ReleaseRunner.run(successor.id, owner: "next-runner")
    assert Releases.get_release(successor.id).status == :running

    assert_lease_released(release.id)
  end

  describe "a release settled by its runner" do
    test "succeeded" do
      script_handlers(%{})
      deployment = insert(:deployment)
      release = plan(deployment)

      assert :ok = ReleaseRunner.run(release.id, owner: "first-runner")

      assert_handed_over(release, deployment, :running)
    end

    test "rolled back" do
      script_handlers(%{fail_at: 2})
      deployment = insert(:deployment)
      release = plan(deployment)

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "first-runner")

      assert_handed_over(release, deployment, :rolled_back)
    end

    test "rollback failed" do
      script_handlers(%{fail_at: 2, compensation_fails: true})
      deployment = insert(:deployment)
      release = plan(deployment)

      assert {:error, {:rollback_failed, _}} =
               ReleaseRunner.run(release.id, owner: "first-runner")

      assert_handed_over(release, deployment, :rollback_failed)
    end

    # A runner that picks up a release already rolling back (its first runner died
    # mid-walk) settles it the same way.
    test "rolled back by a runner that resumed the rollback" do
      script_handlers(%{})
      deployment = insert(:deployment)
      release = plan(deployment)

      {:ok, _} =
        Releases.transition_release(release, :rolling_back, [:planning], error: "interrupted")

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(release.id, owner: "resumer")

      assert_handed_over(release, deployment, :rolled_back)
    end
  end

  describe "a config change whose pull failed" do
    setup :set_mox_global
    setup :verify_on_exit!

    setup do
      Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
      Application.put_env(:homelab, :await_health_interval_ms, 5)

      on_exit(fn ->
        Application.delete_env(:homelab, :ingress_proxy_ensurer)
        Application.delete_env(:homelab, :await_health_interval_ms)
      end)

      template =
        insert(:app_template,
          slug: "web",
          required_env: [],
          default_env: %{},
          volumes: [],
          ports: []
        )

      deployment =
        insert(:deployment,
          app_template: template,
          domain: nil,
          status: :running,
          external_id: "web-old"
        )

      stub(Homelab.Mocks.Orchestrator, :get_service, fn id ->
        {:ok, %{id: id, state: :running, health: :healthy}}
      end)

      %{deployment: deployment}
    end

    test "the next release starts right after the rollback", %{deployment: deployment} do
      stub(Homelab.Mocks.Orchestrator, :pull, fn _spec ->
        {:error, {:pull_failed, "web:latest", :registry_unavailable}}
      end)

      {:ok, failed} = Deployments.reconverge_release(Deployments.get_deployment!(deployment.id))

      assert {:cancel, {:rolled_back, _}} = ReleaseRunner.run(failed.id, owner: "oban-job-1")

      stub(Homelab.Mocks.Orchestrator, :pull, fn spec -> {:ok, "sha256:" <> spec.image} end)
      stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:ok, "web-new"} end)

      {:ok, retry} = Deployments.reconverge_release(Deployments.get_deployment!(deployment.id))

      assert :ok = ReleaseRunner.run(retry.id, owner: "oban-job-2")
      assert Releases.get_release(retry.id).status == :running
      assert Deployments.get_deployment!(deployment.id).external_id == "web-new"

      assert_lease_released(failed.id)
      assert_lease_released(retry.id)
    end
  end
end
