defmodule Homelab.Services.ReconcilerNetnsStoppedChildTest do
  @moduledoc """
  The stale-pin sweep and a netns child the operator stopped: the child has no container,
  so its pin to a replaced donor is not stale, and a stack release the sweep plans for its
  running siblings leaves it stopped.
  """
  use Homelab.DataCase, async: false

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

    # The donor was re-created after both children were created against "vpn-old".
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
        external_id: "vpn-1"
      )

    sonarr =
      insert(:deployment,
        tenant: tenant,
        app_template: template.("sonarr", exposure_mode: :service),
        domain: nil,
        network_parent_id: donor.id,
        netns_parent_external_id: "vpn-old",
        status: :running,
        external_id: "sonarr-old"
      )

    # Stopped by the operator before the donor was re-created: `stop_deployment/1` removed
    # its container and left the pin as it was.
    radarr =
      insert(:deployment,
        tenant: tenant,
        app_template: template.("radarr", exposure_mode: :service),
        domain: nil,
        network_parent_id: donor.id,
        netns_parent_external_id: "vpn-old",
        status: :stopped,
        external_id: nil,
        stop_reason: :operator
      )

    stub_orchestrator(donor, sonarr, radarr)
    start_supervised!({Reconciler, interval: :manual})

    %{donor: donor, sonarr: sonarr, radarr: radarr}
  end

  # Every deploy succeeds under a new id; a deploy of the stopped child is reported back.
  defp stub_orchestrator(donor, sonarr, radarr) do
    test_pid = self()

    stub(Homelab.Mocks.Orchestrator, :pull, fn spec -> {:ok, "sha256:" <> spec.image} end)

    stub(Homelab.Mocks.Orchestrator, :deploy, fn spec ->
      case String.to_integer(spec.deployment_id) do
        id when id == donor.id ->
          {:ok, "vpn-2"}

        id when id == sonarr.id ->
          {:ok, "sonarr-new"}

        id when id == radarr.id ->
          send(test_pid, :stopped_child_deployed)
          {:ok, "radarr-new"}
      end
    end)

    stub(Homelab.Mocks.Orchestrator, :get_service, fn id ->
      {:ok, %{id: id, state: :running, health: :healthy}}
    end)

    stub(Homelab.Mocks.Orchestrator, :undeploy, fn _id -> :ok end)

    stub(Homelab.Mocks.Orchestrator, :list_services, fn ->
      {:ok,
       [donor, sonarr, radarr]
       |> Enum.map(&Deployments.get_deployment!(&1.id).external_id)
       |> Enum.reject(&is_nil/1)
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

  defp notifications_titled(title) do
    Notification |> where([n], n.title == ^title) |> Repo.aggregate(:count)
  end

  test "re-drives the stack for a stale sibling and leaves the stopped child stopped", ctx do
    :ok = Reconciler.sync_now()

    release = Releases.get_active_release(ctx.donor.id)
    assert release, "expected the sweep to plan a stack release"
    ReleaseRunner.run(release.id, owner: "t")
    assert Releases.get_release(release.id).status == :running

    refute_received :stopped_child_deployed

    radarr = Deployments.get_deployment!(ctx.radarr.id)
    assert {radarr.status, radarr.external_id, radarr.stop_reason} == {:stopped, nil, :operator}

    sonarr = Deployments.get_deployment!(ctx.sonarr.id)
    assert {sonarr.external_id, sonarr.netns_parent_external_id} == {"sonarr-new", "vpn-2"}
  end

  test "does not touch a stopped child whose pin names a replaced donor", ctx do
    {:ok, _} = Deployments.update_deployment(ctx.sonarr, %{netns_parent_external_id: "vpn-1"})

    :ok = Reconciler.sync_now()

    assert Releases.get_active_release(ctx.donor.id) == nil
    assert Releases.driving_release(ctx.donor.id) == nil

    radarr = Deployments.get_deployment!(ctx.radarr.id)
    assert {radarr.status, radarr.external_id, radarr.stop_reason} == {:stopped, nil, :operator}
    assert notifications_titled("Network container re-created") == 0
  end
end
