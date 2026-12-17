defmodule Homelab.Services.ReconcilerNetnsFailedReleaseTest do
  @moduledoc """
  A network-namespace stack whose newest release re-created the donor and then did not
  settle cleanly, as the stale-pin sweep finds it afterwards.

  A stack release that fails brings the previous stack back (`SetAsideStack`), so the
  stale pin here is the one an operator's abandon leaves: `Releases.abandon_release/2`
  stops nothing and gives nothing back, so the donor stays re-created and the child stays
  pinned to the container it replaced.
  """
  use Homelab.DataCase, async: false

  # Each release here fails on purpose; the runner logs the rollback.
  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases}
  alias Homelab.Notifications.Notification
  alias Homelab.Repo
  alias Homelab.Services.Reconciler

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 5)

    on_exit(fn ->
      Application.delete_env(:homelab, :ingress_proxy_ensurer)
      Application.delete_env(:homelab, :await_health_interval_ms)
    end)

    tenant = insert(:tenant, slug: "media")

    template = fn slug, attrs ->
      insert(
        :app_template,
        Keyword.merge(
          [slug: slug, required_env: [], default_env: %{}, volumes: [], ports: []],
          attrs
        )
      )
    end

    donor =
      insert(:deployment,
        tenant: tenant,
        app_template:
          template.("gluetun",
            netns_donor_kind: "gluetun",
            exposure_mode: :service,
            ports: [%{"internal" => 8000, "role" => "other"}]
          ),
        domain: nil,
        status: :running,
        external_id: "vpn-old"
      )

    child =
      insert(:deployment,
        tenant: tenant,
        app_template: template.("sonarr", exposure_mode: :service),
        domain: nil,
        network_parent_id: donor.id,
        netns_parent_external_id: "vpn-old",
        status: :running,
        external_id: "sonarr-old"
      )

    %{donor: donor, child: child}
  end

  # Every image pulls. Each donor deploy re-creates it under a new id, as the Docker
  # driver does; the child's replacement keeps failing its healthcheck. Every donor
  # deploy is reported back.
  defp stub_orchestrator(donor, child) do
    test_pid = self()
    counter = :counters.new(1, [])

    stub(Homelab.Mocks.Orchestrator, :pull, fn spec -> {:ok, "sha256:" <> spec.image} end)

    stub(Homelab.Mocks.Orchestrator, :deploy, fn spec ->
      case String.to_integer(spec.deployment_id) do
        id when id == donor.id ->
          :counters.add(counter, 1, 1)
          new_id = "vpn-#{:counters.get(counter, 1)}"
          send(test_pid, {:donor_deployed, new_id})
          {:ok, new_id}

        id when id == child.id ->
          {:error, {:replacement_not_proven, "sonarr-new", {:unhealthy, nil}}}
      end
    end)

    stub(Homelab.Mocks.Orchestrator, :get_service, fn
      "vpn-old" -> {:error, :not_found}
      id -> {:ok, %{id: id, state: :running, health: :healthy}}
    end)

    stub(Homelab.Mocks.Orchestrator, :undeploy, fn _id -> :ok end)

    # The daemon still reports a child whose namespace donor was removed as running: its
    # process lives on, with only a loopback interface left.
    stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
      {:ok,
       [donor, child]
       |> Enum.map(&Deployments.get_deployment!(&1.id).external_id)
       |> Enum.map(&running_service/1)}
    end)

    stub(Homelab.Mocks.Orchestrator, :publish, fn _id, _network -> :ok end)
    stub(Homelab.Mocks.Orchestrator, :unpublish, fn _id, _network -> :ok end)

    stub(Homelab.Mocks.Orchestrator, :set_aside_record, fn id ->
      {:ok, %{"id" => id, "name" => id, "restart_policy" => %{"Name" => "no"}, "running" => true}}
    end)

    stub(Homelab.Mocks.Orchestrator, :set_aside, fn _record -> :ok end)
    stub(Homelab.Mocks.Orchestrator, :remove_set_aside, fn _record -> :ok end)
  end

  defp running_service(id) do
    %{
      id: id,
      name: id,
      state: :running,
      health: :healthy,
      replicas: 1,
      image: "image:latest",
      labels: %{"homelab.managed" => "true"}
    }
  end

  defp run_active_release(donor) do
    release = Releases.get_active_release(donor.id)
    assert release, "expected a release for the stack"
    ReleaseRunner.run(release.id, owner: "oban-job-#{release.id}")
    Releases.get_release(release.id)
  end

  defp notifications_titled(title) do
    Notification |> where([n], n.title == ^title) |> Repo.aggregate(:count)
  end

  # The stack release re-creates the donor, and an operator abandons it before it
  # reaches the child: the donor's row names its new container and the child stays
  # pinned to the old one.
  defp fail_stack_release(donor, child) do
    {:ok, release} = Deployments.redeploy_netns_stack(donor)
    {:ok, _} = Deployments.update_deployment(donor, %{external_id: "vpn-1"})
    {:ok, failed} = Releases.abandon_release(release, by: "admin")

    assert failed.status == :failed
    assert Deployments.get_deployment!(child.id).netns_parent_external_id == "vpn-old"

    failed
  end

  # Several reconciler passes, each running whatever release the pass planned.
  defp sweep(passes, donor) do
    for _pass <- 1..passes do
      :ok = Reconciler.sync_now()

      case Releases.get_active_release(donor.id) do
        nil -> :ok
        _release -> run_active_release(donor)
      end
    end
  end

  test "the sweep does not re-drive a stack whose own failed release left the pin stale", %{
    donor: donor,
    child: child
  } do
    stub_orchestrator(donor, child)
    failed = fail_stack_release(donor, child)

    start_supervised!({Reconciler, interval: :manual})
    sweep(3, donor)

    # No release was planned and the donor was not re-created again.
    refute_received {:donor_deployed, _}
    assert Releases.driving_release(donor.id).id == failed.id
    assert notifications_titled("Release rolled back") == 0

    # The child is reported once: failed, naming the release's failure.
    child = Deployments.get_deployment!(child.id)
    assert child.status == :failed
    assert child.error_message =~ "re-created by a deploy that then failed"
    assert child.error_message =~ "Abandoned by an operator"
    assert notifications_titled("Network container re-created by a failed deploy") == 1
  end

  test "an operator's redeploy that succeeds clears the stale pin", %{
    donor: donor,
    child: child
  } do
    stub_orchestrator(donor, child)
    fail_stack_release(donor, child)

    start_supervised!({Reconciler, interval: :manual})
    sweep(1, donor)

    stub(Homelab.Mocks.Orchestrator, :deploy, fn spec ->
      case String.to_integer(spec.deployment_id) do
        id when id == donor.id -> {:ok, "vpn-2"}
        id when id == child.id -> {:ok, "sonarr-new"}
      end
    end)

    {:ok, release} = Deployments.redeploy(Deployments.get_deployment!(child.id))
    assert run_active_release(donor).id == release.id
    assert Releases.get_release(release.id).status == :running

    child = Deployments.get_deployment!(child.id)
    assert child.external_id == "sonarr-new"
    assert child.netns_parent_external_id == "vpn-2"

    # Nothing is stale any more, so the sweep plans nothing.
    sweep(2, donor)
    assert Releases.driving_release(donor.id).id == release.id
  end

  # Drift that no failed release caused: the newest stack release succeeded, and the
  # donor was re-created afterwards. The sweep re-drives that, as before.
  test "a stale pin after a succeeded stack release is still re-driven", %{
    donor: donor,
    child: child
  } do
    stub_orchestrator(donor, child)

    {:ok, succeeded} =
      Releases.plan_release(donor, [
        %{type: :app_container, resource_handle: %{}},
        %{type: :netns_child_container, resource_handle: %{"deployment_id" => child.id}}
      ])

    succeeded |> Ecto.Changeset.change(status: :running) |> Repo.update!()
    {:ok, _} = Deployments.update_deployment(donor, %{external_id: "vpn-elsewhere"})

    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now()

    redrive = Releases.get_active_release(donor.id)
    assert redrive
    assert redrive.id != succeeded.id
    assert Deployments.get_deployment!(child.id).status == :failed
  end
end
