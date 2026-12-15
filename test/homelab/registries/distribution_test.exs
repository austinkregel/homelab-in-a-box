defmodule Homelab.Registries.DistributionTest do
  use ExUnit.Case, async: true

  alias Homelab.FakeRegistry
  alias Homelab.Registries.Distribution

  describe "endpoint/1" do
    test "a bare official image goes to Docker Hub's registry under library/" do
      assert {:ok,
              %{
                base_url: "https://registry-1.docker.io",
                repository: "library/nginx",
                reference: "latest"
              }} = Distribution.endpoint("nginx")
    end

    test "a Docker Hub namespace is a repository path, not a host" do
      assert {:ok, %{base_url: "https://registry-1.docker.io", repository: "linuxserver/sonarr"}} =
               Distribution.endpoint("linuxserver/sonarr:4.0.19")
    end

    test "every spelling of Docker Hub reaches the same registry" do
      for ref <- ["docker.io/library/alpine:3.19", "index.docker.io/library/alpine:3.19"] do
        assert {:ok, %{base_url: "https://registry-1.docker.io", repository: "library/alpine"}} =
                 Distribution.endpoint(ref)
      end
    end

    test "any other host is its own registry, lscr.io included" do
      assert {:ok, %{base_url: "https://ghcr.io", repository: "owner/app", reference: "v1.0"}} =
               Distribution.endpoint("ghcr.io/owner/app:v1.0")

      assert {:ok, %{base_url: "https://lscr.io", repository: "linuxserver/plex"}} =
               Distribution.endpoint("lscr.io/linuxserver/plex:latest")

      assert {:ok, %{base_url: "https://public.ecr.aws", repository: "bitnami/redis"}} =
               Distribution.endpoint("public.ecr.aws/bitnami/redis:7")
    end

    test "a registry port is not a tag, and loopback registries are plain HTTP" do
      assert {:ok, %{base_url: "http://localhost:5000", repository: "app", reference: "latest"}} =
               Distribution.endpoint("localhost:5000/app")
    end

    test "a digest-pinned reference resolves to the digest" do
      assert {:ok, %{reference: "sha256:abc"}} =
               Distribution.endpoint("ghcr.io/owner/app:v1@sha256:abc")
    end

    test "trims whitespace and rejects what is not a reference" do
      assert {:ok, %{repository: "library/nginx"}} = Distribution.endpoint("  nginx:latest  ")
      assert {:error, :invalid_reference} = Distribution.endpoint("not a ref")
    end
  end

  describe "connect/1" do
    test "follows the registry's own challenge to its token service" do
      registry = FakeRegistry.start(%{"team/app" => %{tags: []}})

      assert {:ok, %Distribution{auth: {:bearer, token}}} =
               Distribution.connect("#{registry.host}/team/app:v1")

      assert token == FakeRegistry.token()

      assert_received {:registry_request, "GET", "/token",
                       %{"scope" => "repository:team/app:pull", "service" => "fake-registry"}, _}
    end

    test "a registry without auth needs no token" do
      registry = FakeRegistry.start(%{"team/app" => %{tags: []}}, auth: :none)
      assert {:ok, %Distribution{auth: nil}} = Distribution.connect("#{registry.host}/team/app")
      refute_received {:registry_request, _, "/token", _, _}
    end

    test "a Basic-auth registry with no stored credentials says so" do
      registry = FakeRegistry.start(%{"team/app" => %{tags: []}}, auth: :basic)

      assert {:error, {:credentials_required, "localhost"}} =
               Distribution.connect("#{registry.host}/team/app")
    end

    test "a token service that refuses is an error, not an anonymous session" do
      registry = FakeRegistry.start(%{"team/app" => %{tags: []}}, token_status: 403)
      assert {:error, {:token_failed, 403}} = Distribution.connect("#{registry.host}/team/app")
    end

    test "an unreachable registry reports the transport failure" do
      assert {:error, {:unreachable, _}} = Distribution.connect("localhost:1/nope")
    end
  end

  describe "tags/1" do
    test "walks every page the registry links to" do
      tags = ["1.0.0", "1.1.0", "1.2.0", "2.0.0", "latest"]
      registry = FakeRegistry.start(%{"team/app" => %{tags: tags}}, page_size: 2)

      {:ok, session} = Distribution.connect("#{registry.host}/team/app")
      assert {:ok, ^tags} = Distribution.tags(session)

      # Three pages of at most two, each carrying the issued token.
      bearer = "Bearer " <> FakeRegistry.token()
      assert_received {:registry_request, "GET", "/v2/team/app/tags/list", %{"n" => _}, ^bearer}

      assert_received {:registry_request, "GET", "/v2/team/app/tags/list", %{"last" => "1.1.0"},
                       ^bearer}

      assert_received {:registry_request, "GET", "/v2/team/app/tags/list", %{"last" => "2.0.0"},
                       ^bearer}
    end

    test "an unknown repository is :not_found, never an empty list" do
      registry = FakeRegistry.start(%{"team/app" => %{tags: ["1"]}})
      {:ok, session} = Distribution.connect("#{registry.host}/team/missing")
      assert {:error, :not_found} = Distribution.tags(session)
    end

    test "a token the registry refuses is :unauthorized, never an empty list" do
      registry = FakeRegistry.start(%{"team/app" => %{tags: ["1"]}})
      {:ok, session} = Distribution.connect("#{registry.host}/team/app")

      assert {:error, {:unauthorized, 401}} =
               Distribution.tags(%{session | auth: {:bearer, "stale"}})
    end
  end

  describe "digest/2" do
    test "reads Docker-Content-Digest from a HEAD of the manifest" do
      registry =
        FakeRegistry.start(%{
          "team/app" => %{
            manifests: %{
              "1.2.0" => %{digest: "sha256:one-two-zero", body: %{"manifests" => []}},
              "1.3.0" => %{digest: "sha256:one-three-zero", body: %{"manifests" => []}}
            }
          }
        })

      {:ok, session} = Distribution.connect("#{registry.host}/team/app:1.2.0")

      assert {:ok, "sha256:one-two-zero"} = Distribution.digest(session)
      assert {:ok, "sha256:one-three-zero"} = Distribution.digest(session, "1.3.0")

      assert_received {:registry_request, "HEAD", "/v2/team/app/manifests/1.2.0", _, _}
    end

    test "a tag the registry does not have is :not_found" do
      registry = FakeRegistry.start(%{"team/app" => %{manifests: %{}}})
      {:ok, session} = Distribution.connect("#{registry.host}/team/app:gone")
      assert {:error, :not_found} = Distribution.digest(session)
    end
  end

  describe "manifest/3 and json_blob/2" do
    test "return decoded JSON" do
      registry =
        FakeRegistry.start(%{
          "team/app" => %{
            manifests: %{
              "v1" => %{digest: "sha256:m", body: %{"config" => %{"digest" => "sha256:cfg"}}}
            },
            blobs: %{"sha256:cfg" => %{"config" => %{"Env" => ["A=1"]}}}
          }
        })

      {:ok, session} = Distribution.connect("#{registry.host}/team/app:v1")

      assert {:ok, %{"config" => %{"digest" => "sha256:cfg"}}} = Distribution.manifest(session)

      assert {:ok, %{"config" => %{"Env" => ["A=1"]}}} =
               Distribution.json_blob(session, "sha256:cfg")
    end
  end
end
