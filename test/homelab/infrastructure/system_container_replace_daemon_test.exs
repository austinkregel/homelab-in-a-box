defmodule Homelab.Infrastructure.SystemContainerReplaceDaemonTest do
  @moduledoc """
  Replacing a running Traefik against a real daemon (`:integration`): the daemon at
  `HOMELAB_TEST_DOCKER_URL`, a throwaway `docker:27-dind` whose port is published on
  127.0.0.1. Never point it at a daemon that runs anything else: the tests create and
  remove `homelab-traefik` and the `homelab-iab-internal` network on it.

  Swarm need not be active on it.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 300_000

  alias Homelab.Docker.{Client, ReqClient}
  alias Homelab.Infrastructure

  @image "traefik:v3.6"

  setup do
    url =
      System.get_env("HOMELAB_TEST_DOCKER_URL") ||
        raise "the :integration tests need HOMELAB_TEST_DOCKER_URL, the TCP URL of a " <>
                "throwaway daemon"

    Application.put_env(:homelab, ReqClient, base_url: url)
    Process.put(:docker_client, ReqClient)

    prev_token = System.get_env("TRAEFIK_DNS_API_TOKEN")
    System.put_env("TRAEFIK_DNS_API_TOKEN", "cf-token-xyz")
    Application.put_env(:homelab, :self_service_url, "http://homelab-iab:4000")
    Application.put_env(:homelab, :await_health_interval_ms, 200)

    on_exit(fn ->
      for name <- ["homelab-traefik", "homelab-traefik-previous", "hiab-port-80-holder"] do
        {:ok, %Req.Response{status: status}} =
          Req.delete("#{url}/containers/#{name}", params: [force: true], retry: false)

        assert status in [204, 404]
      end

      {:ok, %Req.Response{status: status}} =
        Req.delete("#{url}/networks/homelab-iab-internal", retry: false)

      assert status in [204, 404]

      Application.delete_env(:homelab, ReqClient)
      Application.delete_env(:homelab, :self_service_url)
      Application.delete_env(:homelab, :await_health_interval_ms)
      ReqClient.reset_api_version_cache()

      if prev_token,
        do: System.put_env("TRAEFIK_DNS_API_TOKEN", prev_token),
        else: System.delete_env("TRAEFIK_DNS_API_TOKEN")
    end)

    assert :ok = Client.post_stream("/images/create?fromImage=#{@image}")
    assert :ok = Client.post_stream("/images/create?fromImage=alpine:3")
    assert :ok = Infrastructure.ensure_internal_network()
    :ok
  end

  test "a drifted Traefik is replaced by one running the template's Cmd" do
    old = running_old_traefik!(port_bindings: %{})

    assert {:ok, :started} = Infrastructure.ensure_traefik()

    assert {:ok, %{"Id" => new, "State" => %{"Running" => true}, "Config" => %{"Cmd" => cmd}}} =
             Client.get("/containers/homelab-traefik/json")

    assert new != old
    assert "--providers.docker.network=#{Infrastructure.internal_network()}" in cmd
    assert {:error, {:not_found, _}} = Client.get("/containers/#{old}/json")
    assert {:error, {:not_found, _}} = Client.get("/containers/homelab-traefik-previous/json")
  end

  test "a new Traefik publishes both 80 and 443" do
    assert {:ok, :started} = Infrastructure.ensure_traefik()

    assert published_ports() == %{"80/tcp" => ["80"], "443/tcp" => ["443"]}
  end

  # The template's Cmd and Env, and both bindings, but 443 not exposed: Docker before 29
  # runs it without 443.
  test "a running Traefik without 443 is replaced by one that has it, and that one is kept" do
    assert {:ok, :started} = Infrastructure.ensure_traefik()
    assert {:ok, %{"Config" => config}} = Client.get("/containers/homelab-traefik/json")
    assert {:ok, _} = Client.delete("/containers/homelab-traefik?force=true")

    old =
      running_old_traefik!(
        cmd: config["Cmd"],
        env: config["Env"],
        port_bindings: %{
          "80/tcp" => [%{"HostPort" => "80"}],
          "443/tcp" => [%{"HostPort" => "443"}]
        }
      )

    assert published_ports() == %{"80/tcp" => ["80"]}

    assert {:ok, :started} = Infrastructure.ensure_traefik()

    assert {:ok, %{"Id" => new}} = Client.get("/containers/homelab-traefik/json")
    assert new != old
    assert published_ports() == %{"80/tcp" => ["80"], "443/tcp" => ["443"]}

    assert {:ok, :already_running} = Infrastructure.ensure_traefik()
    assert {:ok, %{"Id" => ^new}} = Client.get("/containers/homelab-traefik/json")
  end

  # Port 80 is held by another container, so the new Traefik is created and cannot
  # start. The old one, which binds no host port, is put back and running.
  test "a replacement that cannot start leaves the old Traefik running under its name" do
    holder!()
    old = running_old_traefik!(port_bindings: %{})

    assert {:error, {:create_failed, {:http_error, 500, %{"message" => message}}}} =
             Infrastructure.ensure_traefik()

    assert message =~ "port is already allocated"

    assert {:ok, %{"Id" => ^old, "State" => %{"Running" => true}} = inspected} =
             Client.get("/containers/homelab-traefik/json")

    assert inspected["HostConfig"]["RestartPolicy"]["Name"] == "unless-stopped"
    assert {:error, {:not_found, _}} = Client.get("/containers/homelab-traefik-previous/json")

    assert {:ok, containers} =
             Client.get(
               "/containers/json?all=true&filters=#{URI.encode_www_form(~s({"label":["homelab.system.role=reverse-proxy"]}))}"
             )

    assert [%{"Id" => ^old}] = containers
  end

  # The host ports Traefik is published on, by container port.
  defp published_ports do
    assert {:ok, %{"NetworkSettings" => %{"Ports" => ports}}} =
             Client.get("/containers/homelab-traefik/json")

    for {port, [_ | _] = bindings} <- ports, into: %{} do
      {port, bindings |> Enum.map(& &1["HostPort"]) |> Enum.uniq()}
    end
  end

  defp running_old_traefik!(opts) do
    port_bindings = Keyword.fetch!(opts, :port_bindings)

    assert {:ok, %{"Id" => id}} =
             Client.post("/containers/create?name=homelab-traefik", %{
               "Image" => @image,
               "Cmd" => Keyword.get(opts, :cmd, ["--log.level=INFO"]),
               "Env" => Keyword.get(opts, :env, []),
               "Labels" => %{"homelab.system" => "true", "homelab.system.role" => "reverse-proxy"},
               "HostConfig" => %{
                 "NetworkMode" => Infrastructure.internal_network(),
                 "PortBindings" => port_bindings,
                 "RestartPolicy" => %{"Name" => "unless-stopped"}
               }
             })

    assert {:ok, _} = Client.post("/containers/#{id}/start")
    id
  end

  defp holder! do
    assert {:ok, %{"Id" => id}} =
             Client.post("/containers/create?name=hiab-port-80-holder", %{
               "Image" => "alpine:3",
               "Cmd" => ["sleep", "3600"],
               "ExposedPorts" => %{"80/tcp" => %{}},
               "HostConfig" => %{"PortBindings" => %{"80/tcp" => [%{"HostPort" => "80"}]}}
             })

    assert {:ok, _} = Client.post("/containers/#{id}/start")
  end
end
