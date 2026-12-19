defmodule Homelab.Backups.HoldTest do
  @moduledoc """
  While a backup has an app stopped, nothing else in HIAB acts on it, and whatever happens
  to the run the app is started again.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.BackupDaemon
  alias Homelab.Backups
  alias Homelab.Backups.Hold
  alias Homelab.BackupTarget
  alias Homelab.Deployments
  alias Homelab.Deployments.Releases
  alias Homelab.Docker.HelperContainer
  alias Homelab.Mocks.Orchestrator
  alias Homelab.Services.{ActivityLog, BackupScheduler, BackupSupervisor, DockerEventListener}

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  # An orchestrator that says what it was asked to do, in order.
  setup do
    BackupTarget.configure_local()
    test = self()

    Orchestrator
    |> stub(:pause_record, fn id -> {:ok, %{"id" => id, "running" => id != "off"}} end)
    |> stub(:pause, fn %{"id" => id} -> tell(test, {:pause, id}) end)
    |> stub(:resume, fn %{"id" => id} -> tell(test, {:resume, id}) end)

    :ok
  end

  defp tell(test, message) do
    send(test, message)
    :ok
  end

  defp app(external_id, attrs \\ []),
    do: insert(:deployment, [external_id: external_id, status: :running] ++ attrs)

  defp status(deployment), do: Deployments.get_deployment!(deployment.id).status

  defp told(acc \\ []) do
    receive do
      {verb, id} when verb in [:pause, :resume] -> told([{verb, id} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "an app is stopped, started again, and deploying until it is seen to be ready" do
    Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())
    %{id: id} = deployment = app("a")

    {:ok, hold} = Hold.acquire(deployment, :backup)
    assert told() == []

    {:ok, hold} = Hold.pause(hold)
    assert told() == [pause: "a"]
    assert status(deployment) == :running

    assert {:ok, []} = Hold.release(hold)
    assert told() == [resume: "a"]
    assert status(deployment) == :deploying
    assert_received {:deployment_status, ^id, :deploying}
  end

  test "an app that was stopped keeps its status" do
    deployment = app("off", status: :stopped)
    {:ok, hold} = Hold.acquire(deployment, :backup)
    {:ok, hold} = Hold.pause(hold)
    assert {:ok, []} = Hold.release(hold)

    assert status(deployment) == :stopped
  end

  test "what shares a container's network is stopped before it and started after it" do
    donor = app("donor")
    first = app("first", network_parent_id: donor.id)
    second = app("second", network_parent_id: donor.id)

    {:ok, hold} = Hold.acquire(donor, :backup)
    assert Enum.sort(hold.deployment_ids) == Enum.sort([donor.id, first.id, second.id])

    {:ok, hold} = Hold.pause(hold)
    assert [{:pause, _}, {:pause, _}, {:pause, "donor"}] = told()

    {:ok, []} = Hold.release(hold)
    assert [{:resume, "donor"}, {:resume, _}, {:resume, _}] = told()
  end

  test "an app that cannot be paused is refused with nothing stopped" do
    stub(Orchestrator, :pause_record, fn _id -> {:error, {:on_another_node, ["n2"]}} end)
    deployment = app("a")
    refused = {:error, {:cannot_pause, {:on_another_node, ["n2"]}}}

    {:ok, hold} = Hold.acquire(deployment, :backup)
    assert Hold.check_pausable(hold) == refused
    assert Hold.pause(hold) == refused
    assert told() == []

    # Neither is anything mounted for it: its volumes are on that node.
    {:ok, []} = Hold.release(hold)
    {:ok, job} = Backups.execute_backup(insert(:backup_job, deployment: deployment))
    assert job.error_message =~ "another node"
    refute {:post, "/containers/create"} in BackupDaemon.calls()
  end

  test "one that stops only in part is started again in full" do
    test = self()
    donor = app("donor")
    app("child", network_parent_id: donor.id)

    stub(Orchestrator, :pause, fn
      %{"id" => "donor"} -> {:error, {:not_paused, "donor", :boom}}
      %{"id" => id} -> tell(test, {:pause, id})
    end)

    {:ok, hold} = Hold.acquire(donor, :backup)
    assert Hold.pause(hold) == {:error, {:not_paused, "donor", :boom}}
    {:ok, []} = Hold.release(hold)

    assert told() == [pause: "child", resume: "donor", resume: "child"]
  end

  describe "an app that will not start again" do
    test "is marked failed and returned, and no longer held" do
      stub(Orchestrator, :resume, fn _record -> {:error, {:http_error, 500, "no"}} end)
      %{id: id} = deployment = app("a")
      {:ok, hold} = Hold.acquire(deployment, :backup)
      {:ok, hold} = Hold.pause(hold)

      assert {:ok, [{%{id: ^id}, {:http_error, 500, "no"}}]} = Hold.release(hold)
      assert status(deployment) == :failed
      refute Hold.held?(id)
    end

    test "is announced to admins, and the backup itself still succeeded" do
      admin = insert(:user, role: :admin)
      template = insert(:app_template, slug: "stuck", name: "Stuck")
      deployment = insert(:deployment, app_template: template, external_id: "a", status: :running)
      BackupTarget.seed_service!("stuck", %{"a" => "b"})
      stub(Orchestrator, :resume, fn _record -> {:error, :boom} end)

      assert {:ok, %{status: :completed}} =
               Backups.execute_backup(insert(:backup_job, deployment: deployment))

      assert [%{title: "Stuck did not start again"}] = Homelab.Notifications.list_unread(admin.id)
    end

    test "stays held while Docker cannot be reached" do
      stub(Orchestrator, :resume, fn _record -> {:error, {:connection_error, :down}} end)
      deployment = app("a")
      {:ok, hold} = Hold.acquire(deployment, :backup)
      {:ok, hold} = Hold.pause(hold)

      assert Hold.release(hold) == {:error, {:connection_error, :down}}
      assert Hold.held?(deployment.id)
      assert status(deployment) == :running
    end
  end

  describe "taking turns" do
    test "an app has one hold at a time, and its network's apps share it" do
      donor = app("donor")
      child = app("child", network_parent_id: donor.id)

      {:ok, hold} = Hold.acquire(child, :backup)
      assert Hold.acquire(donor, :restore) == {:error, {:busy, :backup}}

      {:ok, []} = Hold.release(hold)
      assert {:ok, _hold} = Hold.acquire(donor, :restore)
      assert Hold.acquire(child, :backup) == {:error, {:busy, :backup}}
    end

    test "there is no hold while a release has the app" do
      deployment = app("a")
      {:ok, release} = Releases.plan_release(deployment, [%{type: :app_container}])
      assert Hold.acquire(deployment, :backup) == {:error, {:busy, :release}}

      {:ok, _} = Releases.transition_release(release, :failed, [:planning])
      assert {:ok, _hold} = Hold.acquire(deployment, :backup)
    end

    test "a backup waits for the hold to end, and gives up after an hour" do
      template = insert(:app_template, slug: "waits")
      deployment = insert(:deployment, app_template: template)
      BackupTarget.seed_service!("waits", %{"a" => "b"})
      {:ok, _hold} = Hold.acquire(deployment, :restore)

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      job = insert(:backup_job, deployment: deployment, scheduled_at: now)
      assert {:waiting, %{status: :pending, started_at: nil}} = Backups.execute_backup(job)

      old = DateTime.add(now, -3600)
      job = insert(:backup_job, deployment: deployment, scheduled_at: old)
      assert {:ok, %{status: :failed} = job} = Backups.execute_backup(job)
      assert job.error_message =~ "over an hour"
    end

    test "unless_held/2 runs only when none of the apps is held" do
      deployment = app("a")
      other = app("b")
      {:ok, hold} = Hold.acquire(deployment, :backup)

      assert Hold.unless_held([other.id, deployment.id], fn -> flunk("ran") end) == :held
      assert Hold.unless_held([other.id], fn -> :ran end) == :ran

      {:ok, []} = Hold.release(hold)
      assert Hold.unless_held([deployment.id], fn -> :ran end) == :ran
    end
  end

  test "a held app cannot be stopped, restarted or deleted, nor what owns its network" do
    donor = app("donor")
    child = app("child", network_parent_id: donor.id)
    {:ok, _hold} = Hold.acquire(child, :backup)

    assert Deployments.stop_deployment(child) == {:error, :held_for_backup}
    assert Deployments.restart_deployment(child) == {:error, :held_for_backup}
    assert Deployments.destroy_deployment(child) == {:error, :held_for_backup}
    assert Deployments.stop_deployment(donor) == {:error, :held_for_backup}
  end

  test "covers what happened while it stood, read after it has ended" do
    deployment = app("a")
    before = DateTime.utc_now()
    {:ok, hold} = Hold.acquire(deployment, :backup)
    during = DateTime.utc_now()
    assert Hold.covers?(deployment.id, during)

    {:ok, []} = Hold.release(hold)
    assert Hold.covers?(deployment.id, during)
    refute Hold.covers?(deployment.id, DateTime.utc_now())
    refute Hold.covers?(deployment.id, before)
    refute Hold.covers?(app("b").id, during)
  end

  test "a run that died is found by the next scheduler, which starts the app and tidies up" do
    deployment = app("a")
    Phoenix.PubSub.subscribe(Homelab.PubSub, DockerEventListener.topic())
    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

    {:ok, hold} = Hold.acquire(deployment, :backup)
    BackupDaemon.put_source("vol")
    mount = %{"Type" => "volume", "Source" => "vol", "Target" => "/hiab/0"}
    {:ok, helper} = HelperContainer.create([mount], "backup")
    :ok = Hold.track_helper(hold, helper)
    {:ok, _hold} = Hold.pause(hold)

    start_supervised!({BackupSupervisor, enabled: false, interval: :timer.hours(1)})

    assert_receive {:resume, "a"}, 5_000
    assert_receive {:activity_event, %{level: :warn, message: message}}, 5_000
    assert message =~ "still stopped by a backup that did not finish"
    _ = :sys.get_state(BackupScheduler)

    assert Hold.active() == []
    assert BackupDaemon.helpers() == []
    assert status(deployment) == :deploying
  end
end
