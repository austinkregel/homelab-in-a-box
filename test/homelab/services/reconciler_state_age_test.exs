defmodule Homelab.Services.ReconcilerStateAgeTest do
  @moduledoc """
  The reconciler's timed sweeps measured over successive passes, at their real
  thresholds.

  A sweep that times how long a deployment has been in a state has to measure from when
  it entered that state. Each pass also records that it reconciled the row, so these
  tests run the reconciler pass after pass, moving the clock forward between them the
  way the 20 s tick does, and check the sweep still sees the time add up.
  """
  use Homelab.DataCase, async: false
  use Oban.Testing, repo: Homelab.ObanRepo

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.Releases
  alias Homelab.Repo
  alias Homelab.Services.Reconciler

  @moduletag :capture_log

  # The reconciler's default interval.
  @tick_s 20

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)
    Application.delete_env(:homelab, :reconciler)
    Application.delete_env(:homelab, :reconciler_stranded_grace_ms)

    Homelab.Mocks.Orchestrator
    |> stub(:publish, fn _id, _network -> :ok end)
    |> stub(:unpublish, fn _id, _network -> :ok end)
    |> stub(:get_service, fn id ->
      {:ok, services} = Homelab.Config.orchestrator().list_services()
      {:ok, Enum.find(services, &(&1.id == id))}
    end)

    :ok
  end

  # Moves every timestamp stored on the row `seconds` into the past, which is what the
  # row looks like once that much wall-clock time has gone by.
  defp advance_clock!(deployment_id, seconds) do
    %{rows: rows} =
      Repo.query!("""
      SELECT column_name FROM information_schema.columns
      WHERE table_name = 'deployments' AND data_type LIKE 'timestamp%'
      """)

    set =
      Enum.map_join(rows, ", ", fn [column] ->
        ~s["#{column}" = "#{column}" - ($1::int * interval '1 second')]
      end)

    Repo.query!("UPDATE deployments SET #{set} WHERE id = $2", [seconds, deployment_id])
  end

  # One reconciler tick: the clock moves on by the interval, then a pass runs.
  defp tick!(deployment_id) do
    advance_clock!(deployment_id, @tick_s)
    :ok = Reconciler.sync_now()
  end

  describe "the deploy timeout" do
    test "fails a deployment once it has been :deploying for over 120 s of reconciler passes" do
      template = insert(:app_template, health_check: %{"path" => "/health"})

      dep =
        insert(:deployment, app_template: template, status: :pending, external_id: "c1")

      {:ok, _} = Deployments.transition_status(dep, :deploying, [:pending])

      # Running, but its healthcheck never passes.
      stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
        {:ok, [svc("c1", %{state: :running, health: :starting})]}
      end)

      start_supervised!({Reconciler, interval: :manual})

      # 20 s .. 100 s in: inside the timeout.
      for _ <- 1..5 do
        tick!(dep.id)
        assert Deployments.get_deployment!(dep.id).status == :deploying
      end

      # 140 s in.
      tick!(dep.id)
      tick!(dep.id)

      failed = Deployments.get_deployment!(dep.id)
      assert failed.status == :failed
      assert failed.error_message =~ "timed out"
    end
  end

  describe "a :deploying row with no record of where it came from" do
    # What a row that was :deploying when `status_changed_from` was added looks like.
    test "is never failed by the deploy timeout" do
      template = insert(:app_template, health_check: %{"path" => "/health"})

      dep =
        insert(:deployment, app_template: template, status: :deploying, external_id: "c1")

      assert is_nil(Deployments.get_deployment!(dep.id).status_changed_from)

      stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
        {:ok, [svc("c1", %{state: :running, health: :starting})]}
      end)

      start_supervised!({Reconciler, interval: :manual})

      # Ten minutes not ready.
      for _ <- 1..30, do: tick!(dep.id)

      assert Deployments.get_deployment!(dep.id).status == :deploying
    end
  end

  describe "a running app that stops reporting healthy" do
    test "is demoted, never failed by the deploy timeout, and running again once healthy" do
      template = insert(:app_template, health_check: %{"path" => "/health"})

      dep =
        insert(:deployment, app_template: template, status: :running, external_id: "c1")

      {:ok, health} = Agent.start_link(fn -> :unhealthy end)

      stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
        {:ok, [svc("c1", %{state: :running, health: Agent.get(health, & &1)})]}
      end)

      start_supervised!({Reconciler, interval: :manual})
      :ok = Reconciler.sync_now()
      assert Deployments.get_deployment!(dep.id).status == :deploying

      # Ten minutes unhealthy.
      for _ <- 1..30, do: tick!(dep.id)
      assert Deployments.get_deployment!(dep.id).status == :deploying

      Agent.update(health, fn _ -> :healthy end)
      tick!(dep.id)

      assert Deployments.get_deployment!(dep.id).status == :running
    end
  end

  test "a pass records the reconcile without moving when the row entered its status" do
    template = insert(:app_template, health_check: %{"path" => "/health"})

    dep =
      insert(:deployment, app_template: template, status: :deploying, external_id: "c1")

    stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
      {:ok, [svc("c1", %{state: :running, health: :starting})]}
    end)

    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now()
    advance_clock!(dep.id, @tick_s)
    before = Deployments.get_deployment!(dep.id)

    :ok = Reconciler.sync_now()

    after_pass = Deployments.get_deployment!(dep.id)
    assert DateTime.compare(after_pass.last_reconciled_at, before.last_reconciled_at) == :gt
    assert after_pass.status_changed_at == before.status_changed_at
  end

  describe "stranded :pending adoption" do
    test "plans a release once a pending deployment has waited over 120 s of reconciler passes" do
      stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, []} end)

      dep = insert(:deployment, status: :pending, external_id: nil)

      start_supervised!({Reconciler, interval: :manual})

      # 20 s .. 100 s in: inside the grace window.
      for _ <- 1..5 do
        tick!(dep.id)
        refute Releases.driving_release(dep.id)
      end

      # 140 s in.
      tick!(dep.id)
      tick!(dep.id)

      release = Releases.driving_release(dep.id)
      assert release, "the stranded deployment should have been given a release"
      assert release.deployment_id == dep.id
    end
  end

  defp svc(id, attrs) do
    Map.merge(
      %{
        id: id,
        name: id,
        state: :running,
        health: :none,
        replicas: 1,
        image: "testapp:latest",
        labels: %{"homelab.managed" => "true"}
      },
      attrs
    )
  end
end
