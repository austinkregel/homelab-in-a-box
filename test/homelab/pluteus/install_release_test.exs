defmodule Homelab.Pluteus.InstallReleaseTest do
  @moduledoc """
  The release that installs Pluteus, run by the real `DockerEngine` against
  `Homelab.Test.NetnsDaemon`: one that fails leaves nothing.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Deployments, Pluteus, StackDaemon, Tenants}
  alias Homelab.Deployments.{Deployment, DeploymentSecret, Release, ReleaseRunner, Releases}
  alias Homelab.Test.NetnsDaemon

  @volumes [
    "homelab-media-pluteus-data-corpora",
    "homelab-media-pluteus-data-inbox",
    "homelab-media-pluteus-data-storage",
    "homelab-media-pluteus-db-var-lib-postgresql-data",
    "homelab-media-pluteus-work-db-var-lib-postgresql-data"
  ]
  @db_volume Enum.at(@volumes, 3)
  @no_space {:error, {:http_error, 500, "no space"}}

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    StackDaemon.put_env(:orchestrator, Homelab.Orchestrators.DockerEngine)
    StackDaemon.put_env(:docker_client, Homelab.Mocks.DockerClient)
    StackDaemon.put_env(:ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    StackDaemon.put_env(:await_health_interval_ms, 1)
    StackDaemon.put_env(:failed_install_retry_ms, 1)

    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.DnsProvider, :create_record, fn _zone, _rec -> {:ok, %{id: "rec"}} end)
    stub(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, _id -> :ok end)

    {:ok, daemon} = NetnsDaemon.start_link()
    NetnsDaemon.stub!(daemon)
    %{daemon: daemon}
  end

  defp install!(space \\ %{name: "Media", slug: "media"}) do
    assert {:ok, %{release: release}} =
             Pluteus.install(%{
               space: space,
               domain: "media.example.test",
               oidc_issuer: "https://login.example.test",
               oidc_client_id: "pluteus",
               oidc_client_secret: "shh",
               folders: []
             })

    release
  end

  defp run(release), do: ReleaseRunner.run(release.id, owner: "t")

  defp fail_app(daemon, release),
    do: NetnsDaemon.plan(daemon, release.deployment_id, %{start: @no_space})

  test "runs all four", %{daemon: daemon} do
    release = install!()
    run(release)

    assert Releases.get_release(release.id).status == :running
    assert for(c <- NetnsDaemon.containers(daemon), do: c.state) == List.duplicate("running", 4)
    assert NetnsDaemon.removed_volumes(daemon) == []
  end

  test "that fails takes the apps, their volumes and the new space with it", context do
    admin = insert(:user, role: :admin)
    release = install!()
    fail_app(context.daemon, release)
    Phoenix.PubSub.subscribe(Homelab.PubSub, Releases.topic(release.deployment_id))

    assert {:cancel, {:rolled_back, _}} = run(release)

    assert NetnsDaemon.containers(context.daemon) == []
    assert Enum.sort(NetnsDaemon.removed_volumes(context.daemon)) == @volumes
    for schema <- [Deployment, DeploymentSecret, Release], do: assert(Repo.all(schema) == [])
    assert Tenants.get_tenant_by_slug("media") == {:error, :not_found}

    assert_received {:install_undone, reason}
    assert reason =~ "Pluteus was not installed"
    assert reason =~ "no space"

    assert [%{title: "Install failed", body: ^reason, link: nil}] =
             Homelab.Notifications.list_recent(admin.id)
  end

  test "that fails keeps the space it went into, and can be tried again", %{daemon: daemon} do
    tenant = insert(:tenant, slug: "media")
    release = install!(tenant.id)
    fail_app(daemon, release)
    run(release)
    assert {:ok, _} = Tenants.get_tenant(tenant.id)

    release = install!(tenant.id)
    run(release)
    assert Releases.get_release(release.id).status == :running
  end

  test "that fails keeps a volume another app mounts by then", %{daemon: daemon} do
    release = install!()
    fail_app(daemon, release)

    insert(:deployment,
      app_template: insert(:app_template, volumes: []),
      volumes_override: [
        %{"container_path" => "/db", "type" => "volume", "source" => @db_volume}
      ]
    )

    run(release)
    assert Enum.sort(NetnsDaemon.removed_volumes(daemon)) == @volumes -- [@db_volume]
  end

  test "that fails and cannot delete a volume keeps the apps and says so", %{daemon: daemon} do
    release = install!()
    fail_app(daemon, release)
    NetnsDaemon.fail_volume_delete(daemon, @db_volume, {:error, {:conflict, "in use"}})

    run(release)
    release = Releases.get_release(release.id)
    assert release.status == :rollback_failed
    assert release.error_message =~ "in use"
    assert length(Repo.all(Deployment)) == 4
  end

  describe "that fails after it took over a DNS record" do
    # The release's own rollback deletes the records it created, and this one was there.
    setup %{daemon: daemon} do
      release = install!()

      record =
        insert(:dns_record,
          dns_zone: insert(:dns_zone, name: "example.test"),
          deployment: Deployments.get_deployment!(release.deployment_id),
          name: "media",
          scope: :internal,
          provider_record_id: "rec_before"
        )

      fail_app(daemon, release)
      %{release: release, record: record}
    end

    test "deletes it with the apps", %{release: release, record: record} do
      test = self()

      stub(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, id ->
        send(test, {:deleted, id})
        :ok
      end)

      run(release)
      assert_received {:deleted, "rec_before"}
      assert Homelab.Networking.get_dns_record(record.id) == {:error, :not_found}
      assert Repo.all(Deployment) == []
    end

    test "keeps the apps and their volumes when the provider refuses", context do
      stub(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, _id ->
        {:error, {:api_error, 403, "read only"}}
      end)

      run(context.release)
      release = Releases.get_release(context.release.id)
      assert release.status == :rollback_failed
      assert release.error_message =~ "Mock DNS answered 403: read only"
      assert length(Repo.all(Deployment)) == 4
      assert NetnsDaemon.removed_volumes(context.daemon) == []
    end
  end

  test "whose rollback was interrupted finishes it when it is resumed", %{daemon: daemon} do
    release = install!()

    {:ok, _} = Releases.transition_release(release, :provisioning, [:planning])

    {:ok, _} =
      Releases.transition_release(release, :rolling_back, [:provisioning], error: "no space")

    run(release)
    assert Repo.all(Deployment) == []
    assert Enum.sort(NetnsDaemon.removed_volumes(daemon)) == @volumes
  end

  test "once it is installed, a deploy that fails deletes nothing", %{daemon: daemon} do
    release = install!()
    run(release)
    app = Deployments.get_deployment!(release.deployment_id)

    assert {:ok, again} = Deployments.redeploy(app)
    NetnsDaemon.plan(daemon, app.id, %{start: @no_space})
    run(again)

    refute Releases.get_release(again.id).status == :running
    assert length(Repo.all(Deployment)) == 4
    assert NetnsDaemon.removed_volumes(daemon) == []
  end
end
