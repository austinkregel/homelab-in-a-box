defmodule Homelab.Deployments.NetnsDonorStopTest do
  @moduledoc """
  Stopping a network-namespace donor stops every child that has a container in its
  namespace first, recording that the child is stopped because its donor is. A child
  that cannot be stopped fails the donor's stop and leaves the donor running. Starting
  the donor again brings back the children stopped with it; a child the operator stopped
  stays stopped.

  Real releases drive the real `DockerEngine` against `Homelab.Test.NetnsDaemon`.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.{ReleaseRunner, Releases}
  alias Homelab.Test.NetnsDaemon

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    insert(:user, role: :admin)

    previous =
      for key <- [
            :orchestrator,
            :docker_client,
            :ingress_proxy_ensurer,
            :await_health_interval_ms
          ],
          do: {key, Application.fetch_env(:homelab, key)}

    Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerEngine)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    Application.put_env(:homelab, :await_health_interval_ms, 1)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:homelab, key, v)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)

    tenant = insert(:tenant, slug: "media")

    donor =
      insert(:deployment,
        tenant: tenant,
        app_template:
          template("vpn",
            image: "vpn:1",
            netns_donor_kind: "gluetun",
            health_check: %{"command" => "true"}
          ),
        domain: nil,
        status: :pending
      )

    children =
      for slug <- ["sonarr", "radarr"] do
        insert(:deployment,
          tenant: tenant,
          app_template: template(slug, image: "#{slug}:1"),
          domain: nil,
          network_parent_id: donor.id,
          status: :pending
        )
      end

    {:ok, release} = Deployments.redeploy_netns_stack(Deployments.get_deployment!(donor.id))
    assert run(release).status == :running

    %{daemon: daemon, donor: donor, children: children}
  end

  defp template(slug, attrs) do
    insert(
      :app_template,
      Keyword.merge(
        [
          slug: slug,
          name: String.capitalize(slug),
          image_origin: :registry,
          exposure_mode: :service,
          required_env: [],
          default_env: %{},
          volumes: [],
          ports: [],
          health_check: %{},
          resource_limits: %{}
        ],
        attrs
      )
    )
  end

  defp run(release) do
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  defp row(deployment), do: Deployments.get_deployment!(deployment.id)

  defp removes_since(daemon, log_before) do
    for {:remove, id} <- Enum.drop(NetnsDaemon.log(daemon), length(log_before)), do: id
  end

  describe "stopping the donor" do
    test "removes every child's container before the donor's and records why each stopped",
         ctx do
      donor = row(ctx.donor)
      child_containers = Enum.map(ctx.children, &row(&1).external_id)
      log_before = NetnsDaemon.log(ctx.daemon)

      assert {:ok, stopped} = Deployments.stop_deployment(donor)

      assert {stopped.status, stopped.external_id, stopped.stop_reason} ==
               {:stopped, nil, :operator}

      for child <- ctx.children do
        child = row(child)

        assert {child.status, child.external_id, child.stop_reason} ==
                 {:stopped, nil, :donor_stopped}
      end

      assert removes_since(ctx.daemon, log_before) == child_containers ++ [donor.external_id]
      assert NetnsDaemon.containers(ctx.daemon) == []
    end

    test "keeps the operator's mark on a child the operator had already stopped", ctx do
      [sonarr, radarr] = ctx.children
      assert {:ok, _} = Deployments.stop_deployment(row(radarr))

      assert {:ok, _} = Deployments.stop_deployment(row(ctx.donor))

      assert row(radarr).stop_reason == :operator
      assert row(sonarr).stop_reason == :donor_stopped
    end

    test "fails naming the child whose container could not be removed, and leaves the donor running",
         ctx do
      [donor, sonarr_before, radarr_before] = Enum.map([ctx.donor | ctx.children], &row/1)
      reason = {:http_error, 500, %{"message" => "device or resource busy"}}
      NetnsDaemon.fail_remove(ctx.daemon, sonarr_before.external_id, {:error, reason})

      assert Deployments.stop_deployment(donor) ==
               {:error, {:netns_child_not_stopped, sonarr_before.id, "Sonarr", reason}}

      for before <- [donor, sonarr_before, radarr_before] do
        after_stop = row(before)

        assert {after_stop.status, after_stop.external_id, after_stop.stop_reason} ==
                 {before.status, before.external_id, nil}
      end

      assert NetnsDaemon.connected?(ctx.daemon, donor.external_id)
      assert NetnsDaemon.connected?(ctx.daemon, radarr_before.external_id)
    end
  end

  describe "starting the donor again" do
    test "brings back the children stopped with it and leaves the one the operator stopped",
         ctx do
      [sonarr, radarr] = ctx.children
      assert {:ok, _} = Deployments.stop_deployment(row(radarr))
      assert {:ok, _} = Deployments.stop_deployment(row(ctx.donor))

      assert {:ok, release} = Deployments.start_deployment(row(ctx.donor))
      assert run(release).status == :running

      donor = row(ctx.donor)
      assert NetnsDaemon.connected?(ctx.daemon, donor.external_id)

      sonarr = row(sonarr)
      assert sonarr.stop_reason == nil
      assert sonarr.netns_parent_external_id == donor.external_id
      assert NetnsDaemon.connected?(ctx.daemon, sonarr.external_id)

      radarr = row(radarr)
      assert {radarr.status, radarr.external_id, radarr.stop_reason} == {:stopped, nil, :operator}

      assert Enum.filter(
               NetnsDaemon.containers(ctx.daemon),
               &(&1.deployment_id == to_string(radarr.id))
             ) == []

      assert NetnsDaemon.overlap(ctx.daemon) == []
    end
  end

  describe "reclaiming the donor from a Swarm service" do
    test "is refused, naming the children stopped with it", ctx do
      [sonarr, radarr] = ctx.children
      assert {:ok, _} = Deployments.stop_deployment(row(ctx.donor))

      {1, _} =
        Homelab.Repo.update_all(
          from(d in Homelab.Deployments.Deployment, where: d.id == ^ctx.donor.id),
          set: [external_id: "swarm-service-1"]
        )

      assert Deployments.reclaim_release(row(ctx.donor)) ==
               {:error, {:netns_donor_in_use, [sonarr.id, radarr.id]}}
    end
  end
end
