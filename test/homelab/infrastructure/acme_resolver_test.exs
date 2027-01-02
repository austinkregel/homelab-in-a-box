defmodule Homelab.Infrastructure.AcmeResolverTest do
  @moduledoc """
  Whether Traefik is given the `letsencrypt` certificate resolver at all.

  Traefik builds an ACME provider for every resolver its static config defines, and the
  provider registers a Let's Encrypt account the first time a router names the resolver
  or a stored certificate is due for renewal: it registers before it checks that a
  challenge is configured, and with whatever `acme.email` it was given, empty included
  (`pkg/provider/acme/provider.go`, `getClient` and `initAccount`, v3.6.25). Every routed
  deployment's labels name `letsencrypt`, so a resolver defined while ACME is held back
  registers an account with no contact. Held back therefore means no resolver flag at all.
  """
  # async: false — reads/writes TRAEFIK_DNS_API_TOKEN, :dns_readiness_check and the
  # global settings cache.
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Homelab.Infrastructure

  setup :verify_on_exit!

  @env ["CF_DNS_API_TOKEN=cf-token-xyz"]
  @resolver "--certificatesresolvers."

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    prev_token = System.get_env("TRAEFIK_DNS_API_TOKEN")
    System.put_env("TRAEFIK_DNS_API_TOKEN", "cf-token-xyz")

    prev_url = Application.get_env(:homelab, :self_service_url)
    Application.put_env(:homelab, :self_service_url, "http://homelab-iab:4000")

    prev_dns = Application.get_env(:homelab, :dns_readiness_check)

    on_exit(fn ->
      if prev_token,
        do: System.put_env("TRAEFIK_DNS_API_TOKEN", prev_token),
        else: System.delete_env("TRAEFIK_DNS_API_TOKEN")

      if prev_url,
        do: Application.put_env(:homelab, :self_service_url, prev_url),
        else: Application.delete_env(:homelab, :self_service_url)

      Application.put_env(:homelab, :dns_readiness_check, prev_dns)
    end)

    :ok
  end

  describe "the Cmd Traefik is created with" do
    test "defines no certificate resolver while no ACME email is set" do
      {cmd, _log} = with_log(&created_traefik_cmd/0)

      assert resolver_flags(cmd) == []
    end

    test "defines no certificate resolver while the base domain does not resolve" do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
      Application.put_env(:homelab, :dns_readiness_check, false)

      {cmd, _log} = with_log(&created_traefik_cmd/0)

      assert resolver_flags(cmd) == []
    end

    test "defines the resolver with its storage, email and DNS-01 challenge once ready" do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")

      cmd = created_traefik_cmd()

      assert "--certificatesresolvers.letsencrypt.acme.storage=/letsencrypt/acme.json" in cmd
      assert "--certificatesresolvers.letsencrypt.acme.email=ops@example.com" in cmd
      assert "--certificatesresolvers.letsencrypt.acme.dnschallenge=true" in cmd
      assert "--certificatesresolvers.letsencrypt.acme.dnschallenge.provider=cloudflare" in cmd
    end
  end

  describe "a running Traefik" do
    # Everything the held-back template asks for, plus the storage flag on its own: the
    # resolver defined with no email, which is what the template used to render while
    # held back.
    setup do
      {held_cmd, _log} = with_log(&created_traefik_cmd/0)
      storage = "--certificatesresolvers.letsencrypt.acme.storage=/letsencrypt/acme.json"

      {:ok, contactless_cmd: Enum.uniq(held_cmd ++ [storage])}
    end

    test "that defines the resolver with no email is recreated without it while held back", %{
      contactless_cmd: contactless_cmd
    } do
      test_pid = self()
      stub_running_traefik(contactless_cmd)
      stub_recreate(test_pid)

      {result, _log} = with_log(&Infrastructure.ensure_traefik/0)

      assert result == {:ok, :started}
      assert_received {:deleted, "/containers/old-traefik?force=true"}
      assert_received {:create, body}
      assert resolver_flags(body["Cmd"]) == []
    end

    test "that defines the resolver with no email gets the email once one is set", %{
      contactless_cmd: contactless_cmd
    } do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
      test_pid = self()
      stub_running_traefik(contactless_cmd)
      stub_recreate(test_pid)

      Infrastructure.ensure_traefik()

      assert_received {:create, body}
      assert "--certificatesresolvers.letsencrypt.acme.email=ops@example.com" in body["Cmd"]

      assert "--certificatesresolvers.letsencrypt.acme.storage=/letsencrypt/acme.json" in body[
               "Cmd"
             ]
    end

    # One-way, like every other flag here: a proxy that already has a working resolver is
    # not walked back because the domain stopped resolving.
    test "with a resolver that has an email is left alone while the domain does not resolve" do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
      running_cmd = created_traefik_cmd()
      Application.put_env(:homelab, :dns_readiness_check, false)

      test_pid = self()
      stub_running_traefik(running_cmd)
      stub_recreate(test_pid)

      {result, _log} = with_log(&Infrastructure.ensure_traefik/0)

      assert result == {:ok, :already_running}
      refute_received {:deleted, _}
      refute_received {:create, _}
    end
  end

  defp resolver_flags(cmd), do: Enum.filter(cmd, &String.starts_with?(&1, @resolver))

  # The running Traefik, `old-traefik`, holds the name `homelab-traefik` until it is
  # renamed aside; the one created in its place, `traefik-id`, runs.
  defp stub_running_traefik(cmd) do
    Process.put(:traefik_name_held, true)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

      "/networks?filters=" <> _route_networks, _opts ->
        {:ok, []}

      "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{
           "Id" => "old-traefik",
           "State" => %{"Running" => true},
           "HostConfig" => %{"RestartPolicy" => %{"Name" => "unless-stopped"}},
           "Config" => %{"Cmd" => cmd, "Env" => @env},
           "NetworkSettings" => %{
             "Networks" => %{"homelab-iab-internal" => %{}},
             "Ports" => %{
               "80/tcp" => [%{"HostIp" => "0.0.0.0", "HostPort" => "80"}],
               "443/tcp" => [%{"HostIp" => "0.0.0.0", "HostPort" => "443"}]
             }
           }
         }}

      "/containers/traefik-id/json", _opts ->
        {:ok, %{"State" => %{"Running" => true}}}

      _path, _opts ->
        {:error, {:not_found, %{}}}
    end)

    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    stub(Homelab.Mocks.DockerClient, :upload_archive, fn _name, _path, _tar -> :ok end)
  end

  defp stub_recreate(test_pid) do
    stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
      send(test_pid, {:deleted, path})
      {:ok, %{}}
    end)

    stub_create(test_pid)
  end

  defp stub_create(test_pid) do
    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      cond do
        path == "/containers/create?name=homelab-traefik" and Process.get(:traefik_name_held) ->
          {:error, {:conflict, %{"message" => "name in use"}}}

        path == "/containers/create?name=homelab-traefik" ->
          send(test_pid, {:create, body})
          {:ok, %{"Id" => "traefik-id"}}

        path == "/containers/old-traefik/rename?name=homelab-traefik-previous" ->
          Process.delete(:traefik_name_held)
          {:ok, %{}}

        true ->
          {:ok, %{}}
      end
    end)
  end

  # Drives `ensure_traefik/0` down the create path and returns the Cmd Traefik was
  # created with.
  defp created_traefik_cmd do
    test_pid = self()

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      _path, _opts -> {:error, {:not_found, %{}}}
    end)

    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    stub(Homelab.Mocks.DockerClient, :upload_archive, fn _name, _path, _tar -> :ok end)
    stub_create(test_pid)

    Infrastructure.ensure_traefik()

    assert_received {:create, body}
    body["Cmd"]
  end
end
