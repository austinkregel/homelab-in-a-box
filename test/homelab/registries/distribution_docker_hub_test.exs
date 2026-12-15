defmodule Homelab.Registries.DistributionDockerHubTest do
  @moduledoc """
  Docker Hub routing, end to end, against a fake standing in for registry-1.docker.io.

  Synchronous because pointing Docker Hub at the fake is application config, which
  every async test resolving a Docker Hub ref would otherwise see mid-run.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Homelab.Catalog.Enrichers.ImageInspector
  alias Homelab.FakeRegistry
  alias Homelab.Registries.Distribution

  setup do
    registry =
      FakeRegistry.start(%{
        "library/nginx" => %{
          tags: ["1.25", "1.26", "latest"],
          manifests: %{
            "1.25" => %{digest: "sha256:m", body: %{"config" => %{"digest" => "sha256:hub"}}}
          },
          blobs: %{
            "sha256:hub" => %{
              "config" => %{"Labels" => %{"org.opencontainers.image.title" => "nginx"}}
            }
          }
        }
      })

    Application.put_env(:homelab, Distribution, docker_hub_url: registry.base_url)
    on_exit(fn -> Application.delete_env(:homelab, Distribution) end)

    {:ok, registry: registry}
  end

  test "a bare official image is listed under library/ on Docker Hub's registry" do
    {:ok, session} = Distribution.connect("nginx:1.25")
    assert {:ok, ["1.25", "1.26", "latest"]} = Distribution.tags(session)
    assert_received {:registry_request, "GET", "/v2/library/nginx/tags/list", _, _}
  end

  test "the image inspector reaches Docker Hub through the same routing" do
    capture_log(fn ->
      assert {:ok, result} = ImageInspector.inspect("nginx:1.25")
      assert result.labels["org.opencontainers.image.title"] == "nginx"
    end)

    assert_received {:registry_request, "GET", "/v2/library/nginx/manifests/1.25", _, _}
  end
end
