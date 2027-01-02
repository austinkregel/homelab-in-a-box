defmodule Homelab.Infrastructure.DialledAppsTest do
  @moduledoc """
  An app HIAB's own settings name by its container's name stays reachable from HIAB, by
  way of its space's network.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Infrastructure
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

  describe "where HIAB sends its own traces, metrics and logs" do
    defp send_to(url) do
      key = "OTEL_EXPORTER_OTLP_ENDPOINT"
      previous = System.get_env(key)
      System.put_env(key, url)

      on_exit(fn ->
        if previous, do: System.put_env(key, previous), else: System.delete_env(key)
      end)
    end

    test "puts HIAB on the network of that app's space when its environment names one" do
      send_to("http://homelab_network_controller:4318")

      assert :ok = DialledApps.join_networks()
      assert_received {:posted, "/networks/homelab_tenant_network/connect"}
    end

    # HIAB still sends to the stack until it restarts, and has been taken off its network.
    test "is not looked at when it is the observability stack's, which joins and leaves itself" do
      StackDaemon.sending(%{
        traces: "http://homelab_network_controller:10428",
        metrics: nil,
        logs: nil
      })

      assert DialledApps.networks() == []
    end
  end

  describe "the app that answers forward auth" do
    setup do
      stub(DockerClient, :get, fn
        "/containers/homelab-traefik/json", _opts ->
          {:ok,
           %{
             "Id" => "traefik",
             "NetworkSettings" => %{"Networks" => %{"homelab-iab-internal" => %{}}}
           }}

        path, _opts ->
          StackDaemon.answer(path)
      end)

      :ok
    end

    defp outpost(attrs \\ []) do
      template = insert(:app_template, slug: "outpost", exposure_mode: :service)

      insert(
        :deployment,
        [
          tenant: insert(:tenant, slug: "auth"),
          app_template: template,
          domain: nil,
          external_id: "c-outpost",
          status: :running
        ] ++ attrs
      )
    end

    test "has Traefik on its space's network, although it has no route" do
      outpost()
      set("forward_auth_address", "http://homelab_auth_outpost:9000/outpost/auth/nginx")

      assert DialledApps.traefik_networks() == ["homelab_tenant_auth"]
      assert DialledApps.networks() == []
      assert :ok = DialledApps.join_networks()
      assert_received {:posted, "/networks/homelab_tenant_auth/connect"}
    end

    test "is found by a network alias" do
      outpost(network_aliases_override: ["authentik-proxy"])
      set("forward_auth_address", "http://authentik-proxy:9000/outpost/auth/nginx")

      assert DialledApps.traefik_networks() == ["homelab_tenant_auth"]
    end

    test "is Traefik's to reach where HIAB is on no Docker network itself" do
      StackDaemon.in_container(false)
      outpost()
      set("forward_auth_address", "http://homelab_auth_outpost:9000/outpost/auth/nginx")

      assert :ok = DialledApps.join_networks()
      assert_received {:posted, "/networks/homelab_tenant_auth/connect"}
    end

    test "keeps Traefik on that network, and only while the setting names it" do
      outpost()
      set("forward_auth_address", "http://homelab_auth_outpost:9000/outpost/auth/nginx")

      stub(DockerClient, :get, fn
        "/containers/homelab-traefik/json", _opts ->
          networks = %{"homelab-iab-internal" => %{}, "homelab_tenant_auth" => %{}}
          {:ok, %{"Id" => "traefik", "NetworkSettings" => %{"Networks" => networks}}}

        path, _opts ->
          StackDaemon.answer(path)
      end)

      assert :ok = Infrastructure.sync_traefik_tenant_networks()
      refute_received {:posted, _path}

      set("forward_auth_address", "https://id.example.com/outpost/auth/nginx")
      Infrastructure.sync_traefik_tenant_networks()
      assert_received {:posted, "/networks/homelab_tenant_auth/disconnect"}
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
