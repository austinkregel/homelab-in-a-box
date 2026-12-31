defmodule Homelab.Infrastructure.DialledAppsTest do
  @moduledoc """
  An app HIAB's own settings name by its container's name stays reachable from HIAB, by
  way of its space's network.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Infrastructure.DialledApps
  alias Homelab.Mocks.DockerClient
  alias Homelab.Services.Reconciler
  alias Homelab.{Settings, StackDaemon}

  @moduletag :capture_log

  setup :set_mox_global

  setup do
    StackDaemon.start()
    StackDaemon.on_network(false)
    tenant = insert(:tenant, slug: "network")

    for slug <- ["pihole", "controller"] do
      insert(:deployment,
        tenant: tenant,
        app_template: insert(:app_template, slug: slug),
        external_id: "c-#{slug}",
        status: :running
      )
    end

    :ok
  end

  defp set(key, value) do
    {:ok, _setting} = Settings.set(key, value)
    on_exit(fn -> Settings.evict(key) end)
  end

  for {key, value} <- [
        {"pihole_url", "http://homelab_network_pihole"},
        {"unifi_host", "homelab_network_controller:8443"},
        {"unifi_host", "https://HOMELAB_network_controller:8443/"},
        {"oidc_issuer", "http://homelab_network_controller:9000/application/o/hiab/"},
        {"backup_s3_endpoint", "http://homelab_network_controller:9000"}
      ] do
    test "#{key} = #{value} puts HIAB on the network of that app's space" do
      set(unquote(key), unquote(value))

      assert :ok = DialledApps.join_networks()
      assert_received {:posted, "/networks/homelab_tenant_network/connect"}
    end
  end

  test "settings that name no app of this host join nothing" do
    set("pihole_url", "http://192.0.2.53")
    set("oidc_issuer", "https://id.example.com/application/o/hiab/")
    set("unifi_host", "")

    assert DialledApps.networks() == []
    assert :ok = DialledApps.join_networks()
    refute_received {:posted, _path}
  end

  test "outside a container HIAB is on no Docker network and joins none" do
    StackDaemon.in_container(false)
    set("pihole_url", "http://homelab_network_pihole")

    assert :ok = DialledApps.join_networks()
    refute_received {:posted, _path}
  end

  test "an app that was never deployed has no name to reach" do
    space = insert(:tenant, slug: "empty")
    template = insert(:app_template, slug: "minio")
    insert(:deployment, tenant: space, app_template: template, external_id: nil)
    set("backup_s3_endpoint", "http://homelab_empty_minio:9000")

    assert DialledApps.networks() == []
  end

  test "a network that cannot be joined is reported with Docker's reason" do
    set("pihole_url", "http://homelab_network_pihole")

    stub(DockerClient, :post, fn "/networks/homelab_tenant_network/connect", _body, _opts ->
      {:error, {:http_error, 403, %{"message" => "not attachable"}}}
    end)

    assert {:error, {:apps_not_reachable, [{"homelab_tenant_network", reason}]}} =
             DialledApps.join_networks()

    assert inspect(reason) =~ "not attachable"
  end

  test "the reconciler joins them on every pass, before it moves an app" do
    set("pihole_url", "http://homelab_network_pihole")
    stub(Homelab.Mocks.Orchestrator, :list_services, fn -> {:ok, []} end)

    start_supervised!({Reconciler, interval: :manual})
    :ok = Reconciler.sync_now()

    assert_received {:posted, "/networks/homelab_tenant_network/connect"}
  end
end
