defmodule Homelab.Infrastructure.RegistryCertResolverTest do
  @moduledoc """
  Whether the registry's and the mirror's Traefik routers name the `letsencrypt`
  certificate resolver.

  Traefik is given that resolver only while `Infrastructure.acme_ready?/0` holds
  (`acme_cmd/1`), and a router naming a resolver Traefik does not have makes it log
  "Router uses a nonexistent certificate resolver" on every configuration reload. The
  registry's routers follow the same decision as a deployment's.

  `async: false`: `:dns_readiness_check`, `:base_domain` and `:registry_credentials` are
  global app env.
  """
  use Homelab.DataCase, async: false

  import Mox

  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.Registry

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    previous =
      Map.new([:base_domain, :registry_credentials, :dns_readiness_check], fn key ->
        {key, Application.fetch_env(:homelab, key)}
      end)

    Application.put_env(:homelab, :base_domain, "example.com")
    Application.put_env(:homelab, :registry_credentials, {"bob", "s3cret"})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:homelab, key, value)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    stub_docker()
    :ok
  end

  defp domain_resolves(answer), do: Application.put_env(:homelab, :dns_readiness_check, answer)

  # Every Docker call `ensure_registry/0` and `ensure_registry_proxy/0` make, answered
  # as a daemon that has the network and a Traefik already on it. The create payloads
  # are sent back to the test.
  defp stub_docker do
    test_pid = self()
    line = "bob:$2y$05$abcdefghijklmnopqrstuv"
    framed = <<1, 0, 0, 0, byte_size(line)::32>> <> line

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/networks/" <> _, _opts ->
        {:ok, %{}}

      # No replace was left unfinished.
      "/containers/" <> rest, _opts
      when rest in ["homelab-registry-previous/json", "homelab-registry-proxy-previous/json"] ->
        {:error, {:not_found, %{}}}

      "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{"Id" => "tid", "NetworkSettings" => %{"Networks" => %{"homelab-iab-internal" => %{}}}}}

      path, _opts ->
        if path =~ "/logs?stdout=true", do: {:ok, framed}, else: {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    stub(Homelab.Mocks.DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)
    stub(Homelab.Mocks.DockerClient, :upload_archive, fn _c, _path, _tar -> :ok end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      cond do
        path == "/containers/create?name=homelab-registry" ->
          send(test_pid, {:created, "registry", body})
          {:ok, %{"Id" => "reg"}}

        path == "/containers/create?name=homelab-registry-proxy" ->
          send(test_pid, {:created, "registryproxy", body})
          {:ok, %{"Id" => "proxy"}}

        path == "/containers/create" ->
          {:ok, %{"Id" => "htp"}}

        String.ends_with?(path, "/wait") ->
          {:ok, %{"StatusCode" => 0}}

        true ->
          {:ok, %{}}
      end
    end)
  end

  # The labels each registry container is created with, keyed by its router name.
  defp created_labels do
    assert {:ok, :started} = Registry.ensure_registry()
    assert {:ok, :started} = Registry.ensure_registry_proxy()

    assert_received {:created, "registry", registry}
    assert_received {:created, "registryproxy", proxy}

    %{"registry" => registry["Labels"], "registryproxy" => proxy["Labels"]}
  end

  defp resolver(labels, router), do: labels["traefik.http.routers.#{router}.tls.certresolver"]

  test "neither router names a resolver while no ACME email is set" do
    domain_resolves(true)
    refute Infrastructure.acme_ready?()

    for {router, labels} <- created_labels() do
      assert labels["traefik.http.routers.#{router}.tls"] == "true"
      assert resolver(labels, router) == nil
    end
  end

  test "neither router names a resolver while the base domain does not resolve" do
    {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
    domain_resolves(false)
    refute Infrastructure.acme_ready?()

    for {router, labels} <- created_labels() do
      assert labels["traefik.http.routers.#{router}.tls"] == "true"
      assert resolver(labels, router) == nil
    end
  end

  test "both routers name letsencrypt once ACME is ready" do
    {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
    domain_resolves(true)
    assert Infrastructure.acme_ready?()

    for {router, labels} <- created_labels() do
      assert resolver(labels, router) == "letsencrypt"
      assert labels["traefik.http.routers.#{router}.tls.domains[0].main"] == "example.com"
      assert labels["traefik.http.routers.#{router}.tls.domains[0].sans"] == "*.example.com"
    end
  end
end
