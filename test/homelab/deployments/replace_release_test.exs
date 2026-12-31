defmodule Homelab.Deployments.ReplaceReleaseTest do
  @moduledoc """
  A release that puts an app in place of another, and deletes the other with its volumes.
  Real releases drive the real `DockerEngine` against `Homelab.Test.NetnsDaemon`.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Deployments, StackDaemon}
  alias Homelab.Deployments.{Deployment, ReleaseRunner, Releases, ReleaseStep}
  alias Homelab.Deployments.ReleaseSteps.RemoveReplacedApp
  alias Homelab.Test.NetnsDaemon

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    StackDaemon.put_env(:orchestrator, Homelab.Orchestrators.DockerEngine)
    StackDaemon.put_env(:docker_client, Homelab.Mocks.DockerClient)
    StackDaemon.put_env(:ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    StackDaemon.put_env(:await_health_interval_ms, 1)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)

    tenant = insert(:tenant, slug: "home")
    old = deployment(tenant, "old", "old:1", [volume("old-data"), volume("shared", "/shared")])
    {:ok, release} = Deployments.deploy_release(old)
    assert run(release).status == :running

    deployment(tenant, "other", "other:1", [volume("shared", "/shared")])
    new = deployment(tenant, "new", "new:1", [volume("new-data")])

    %{daemon: daemon, old: row(old), new: new}
  end

  defp deployment(tenant, slug, image, volumes) do
    template =
      insert(:app_template,
        slug: slug,
        name: String.capitalize(slug),
        image: image,
        image_origin: :registry,
        exposure_mode: :service,
        default_env: %{},
        volumes: [],
        ports: [],
        health_check: %{},
        resource_limits: %{}
      )

    insert(:deployment,
      tenant: tenant,
      app_template: template,
      domain: nil,
      status: :pending,
      volumes_override: volumes
    )
  end

  defp volume(source, path \\ "/data"),
    do: %{"container_path" => path, "type" => "volume", "source" => source}

  defp run(release) do
    ReleaseRunner.run(release.id, owner: "t")
    Releases.get_release(release.id)
  end

  defp row(deployment), do: Deployments.get_deployment!(deployment.id)

  defp replace(new, old), do: Deployments.deploy_release(new, [], replacing: [old])

  defp removal(release), do: Enum.find(release.steps, &(&1.type == :remove_replaced_app))

  # A release that replaces `old` and whose new app does not start.
  defp failed_replace(daemon, new, old) do
    NetnsDaemon.plan(daemon, new.id, %{start: {:error, {:http_error, 500, "no space"}}})
    assert {:ok, release} = replace(new, old)
    run(release)
  end

  test "deletes the old app and the volumes only it mounts, once the new one runs", context do
    %{daemon: daemon, old: old, new: new} = context
    assert {:ok, release} = replace(new, old)
    release = run(release)

    assert release.status == :running
    assert Repo.get(Deployment, old.id) == nil
    assert NetnsDaemon.named(daemon, "homelab_home_old") == nil
    assert NetnsDaemon.named(daemon, "homelab_home_new").state == "running"
    assert NetnsDaemon.removed_volumes(daemon) == ["old-data"]

    assert %{status: :completed, reason_message: nil, resource_handle: handle} = removal(release)
    assert %{"app" => "Old", "volumes" => ["old-data"], "volumes_kept" => 0} = handle

    log = NetnsDaemon.log(daemon)
    started = Enum.find_index(log, &(&1 == {:start, row(new).external_id}))
    removed = Enum.find_index(log, &(&1 == {:remove, old.external_id}))
    assert is_integer(started) and is_integer(removed) and started < removed
  end

  test "that fails deletes nothing", %{daemon: daemon, old: old, new: new} do
    release = failed_replace(daemon, new, old)

    assert release.status != :running
    assert removal(release).status == :pending
    assert row(old).external_id == old.external_id
    assert NetnsDaemon.named(daemon, "homelab_home_old").state == "running"
    assert NetnsDaemon.removed_volumes(daemon) == []
  end

  test "an app whose DNS record will not go stays as it is, and the release goes on", context do
    %{daemon: daemon, old: old, new: new} = context

    insert(:dns_record,
      dns_zone: insert(:dns_zone, name: "example.com"),
      deployment: old,
      name: "old",
      scope: :internal,
      provider_record_id: "rec_old"
    )

    expect(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, "rec_old" ->
      {:error, {:api_error, 403, "read only"}}
    end)

    assert {:ok, release} = replace(new, old)
    release = run(release)

    assert release.status == :running
    assert %{status: :failed, reason_message: message} = removal(release)
    assert message =~ "old.example.com"
    assert message =~ "Mock DNS answered 403: read only"
    assert row(old).status == old.status
    assert NetnsDaemon.named(daemon, "homelab_home_old").state == "running"
    assert NetnsDaemon.removed_volumes(daemon) == []
  end

  test "an app Docker will not delete stays, and the release goes on", context do
    %{daemon: daemon, old: old, new: new} = context
    NetnsDaemon.fail_remove(daemon, old.external_id, {:error, {:http_error, 500, "busy"}})
    assert {:ok, release} = replace(new, old)
    release = run(release)

    assert release.status == :running
    assert removal(release).status == :failed
    assert row(old).status == :failed
    assert NetnsDaemon.removed_volumes(daemon) == []
  end

  test "a volume Docker will not delete is named on the step, and the app is gone", context do
    %{daemon: daemon, old: old, new: new} = context
    NetnsDaemon.fail_volume_delete(daemon, "old-data", {:error, {:conflict, "in use"}})
    assert {:ok, release} = replace(new, old)
    release = run(release)

    assert release.status == :running
    assert Repo.get(Deployment, old.id) == nil
    step = removal(release)
    assert {step.status, step.reason_type} == {:completed, "note"}
    assert step.reason_message =~ "Not every volume of Old was deleted."
    assert step.resource_handle["volumes_kept"] == 1
  end

  # HIAB stopped between deleting the app and its volumes.
  test "a run that was cut short deletes the volumes it wrote down", context do
    %{daemon: daemon, old: old} = context
    Repo.delete!(old)

    step = %ReleaseStep{
      resource_handle: %{"deployment_id" => old.id, "app" => "Old", "volumes" => ["old-data"]}
    }

    assert {:ok, %{"volumes" => ["old-data"], "volumes_kept" => 0}} =
             RemoveReplacedApp.run(step, %{})

    assert NetnsDaemon.removed_volumes(daemon) == ["old-data"]
  end

  test "there is no way back for the app", %{old: old} do
    step = %ReleaseStep{resource_handle: %{"deployment_id" => old.id, "app" => "Old"}}

    assert RemoveReplacedApp.compensate(step, %{}) ==
             {:error, {:replaced_app_not_restored, "Old"}}
  end

  describe "planning" do
    test "is refused while the old app is being deployed", %{old: old, new: new} do
      assert {:ok, _} = Deployments.deploy_release(old)
      assert {:error, {:release_in_flight, id}} = replace(new, old)
      assert id == old.id
    end

    test "is not handed over to a later save of the new app", %{old: old, new: new} do
      assert {:ok, release} = replace(new, old)
      assert {:error, {:release_in_flight, _}} = Deployments.start_deployment(row(new))
      refute Releases.get_release(release.id).status == :superseded
    end

    test "a redeploy of the new app still replaces the old one that is left", context do
      %{daemon: daemon, old: old, new: new} = context
      failed_replace(daemon, new, old)

      assert {:ok, again} = Deployments.redeploy(row(new))
      assert removal(again).resource_handle["deployment_id"] == old.id
      assert run(again).status == :running
      assert Repo.get(Deployment, old.id) == nil

      assert {:ok, after_that} = Deployments.redeploy(row(new))
      assert removal(after_that) == nil
    end

    test "a redeploy of the old app deploys it alone", context do
      %{daemon: daemon, old: old, new: new} = context
      failed_replace(daemon, new, old)

      assert {:ok, own} = Deployments.redeploy(row(old))
      assert own.deployment_id == old.id
      assert removal(own) == nil
    end
  end
end
