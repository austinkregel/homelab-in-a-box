defmodule Homelab.Catalog.Enrichers.ImageInspectorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Homelab.Catalog.Enrichers.ImageInspector
  alias Homelab.FakeRegistry

  describe "parse_exposed_ports/1" do
    test "returns empty list for nil" do
      assert ImageInspector.parse_exposed_ports(nil) == []
    end

    test "parses TCP port specification" do
      ports = ImageInspector.parse_exposed_ports(%{"80/tcp" => %{}})
      assert length(ports) == 1
      port = hd(ports)
      assert port["internal"] == "80"
      assert port["external"] == "80"
      assert port["optional"] == false
    end

    test "parses multiple ports" do
      ports =
        ImageInspector.parse_exposed_ports(%{
          "80/tcp" => %{},
          "443/tcp" => %{},
          "8080/tcp" => %{}
        })

      assert length(ports) == 3
      internals = Enum.map(ports, & &1["internal"])
      assert "80" in internals
      assert "443" in internals
      assert "8080" in internals
    end

    test "parses UDP port specification, keeping the transport and not just the number" do
      # Asserting only on "internal" is what let the protocol be silently dropped: the
      # number survives the loss, so the port map still looks entirely correct.
      ports = ImageInspector.parse_exposed_ports(%{"53/udp" => %{}})
      assert hd(ports)["internal"] == "53"
      assert hd(ports)["protocol"] == "udp"
    end

    test "labels a tcp port and a suffix-less key as tcp" do
      assert hd(ImageInspector.parse_exposed_ports(%{"80/tcp" => %{}}))["protocol"] == "tcp"
      assert hd(ImageInspector.parse_exposed_ports(%{"80" => %{}}))["protocol"] == "tcp"
    end

    test "includes role from PortRoles" do
      ports = ImageInspector.parse_exposed_ports(%{"80/tcp" => %{}})
      assert is_binary(hd(ports)["role"]) or is_nil(hd(ports)["role"])
    end
  end

  describe "parse_volumes/1" do
    test "returns empty list for nil" do
      assert ImageInspector.parse_volumes(nil) == []
    end

    test "parses volume paths" do
      volumes = ImageInspector.parse_volumes(%{"/data" => %{}, "/config" => %{}})
      assert length(volumes) == 2
      paths = Enum.map(volumes, & &1["path"])
      assert "/data" in paths
      assert "/config" in paths
    end

    test "includes optional flag" do
      volumes = ImageInspector.parse_volumes(%{"/data" => %{}})
      assert hd(volumes)["optional"] == false
    end
  end

  describe "parse_env/1" do
    test "returns empty list for nil" do
      assert ImageInspector.parse_env(nil) == []
    end

    test "parses KEY=VALUE format" do
      env = ImageInspector.parse_env(["APP_PORT=8080", "NODE_ENV=production"])
      assert length(env) == 2
      keys = Enum.map(env, & &1["key"])
      assert "APP_PORT" in keys
      assert "NODE_ENV" in keys
    end

    test "handles env without value" do
      env = ImageInspector.parse_env(["MY_VAR"])
      assert length(env) == 1
      assert hd(env)["key"] == "MY_VAR"
      assert hd(env)["value"] == ""
    end

    test "filters out system environment variables" do
      env =
        ImageInspector.parse_env([
          "APP_PORT=8080",
          "PATH=/usr/bin",
          "HOME=/root",
          "HOSTNAME=container",
          "LANG=en_US.UTF-8",
          "NODE_VERSION=18.0.0",
          "GOPATH=/go",
          "S6_VERBOSITY=1"
        ])

      keys = Enum.map(env, & &1["key"])
      assert "APP_PORT" in keys
      refute "PATH" in keys
      refute "HOME" in keys
      refute "HOSTNAME" in keys
      refute "LANG" in keys
      refute "NODE_VERSION" in keys
      refute "GOPATH" in keys
      refute "S6_VERBOSITY" in keys
    end
  end

  describe "system_env?/1" do
    test "recognizes exact matches" do
      assert ImageInspector.system_env?("MEMORY_LIMIT")
      assert ImageInspector.system_env?("LSIO_FIRST_PARTY")
    end

    test "recognizes prefix matches" do
      assert ImageInspector.system_env?("PATH")
      assert ImageInspector.system_env?("HOME")
      assert ImageInspector.system_env?("PYTHON_VERSION")
      assert ImageInspector.system_env?("JAVA_HOME")
      assert ImageInspector.system_env?("PHP_VERSION")
      assert ImageInspector.system_env?("DOTNET_ROOT")
      assert ImageInspector.system_env?("NVIDIA_VISIBLE_DEVICES")
    end

    test "rejects non-system vars" do
      refute ImageInspector.system_env?("APP_PORT")
      refute ImageInspector.system_env?("DB_HOST")
      refute ImageInspector.system_env?("REDIS_URL")
      refute ImageInspector.system_env?("MY_CUSTOM_VAR")
    end
  end

  describe "extract_metadata/1" do
    test "extracts from config key" do
      config = %{
        "config" => %{
          "ExposedPorts" => %{"80/tcp" => %{}},
          "Volumes" => %{"/data" => %{}},
          "Env" => ["APP_PORT=8080"],
          "Labels" => %{"maintainer" => "test"}
        }
      }

      result = ImageInspector.extract_metadata(config)
      assert length(result.ports) == 1
      assert length(result.volumes) == 1
      assert length(result.env) == 1
      assert result.labels["maintainer"] == "test"
    end

    test "falls back to container_config key" do
      config = %{
        "container_config" => %{
          "ExposedPorts" => %{"443/tcp" => %{}},
          "Volumes" => nil,
          "Env" => nil,
          "Labels" => %{}
        }
      }

      result = ImageInspector.extract_metadata(config)
      assert length(result.ports) == 1
      assert result.volumes == []
      assert result.env == []
    end

    test "handles empty config" do
      result = ImageInspector.extract_metadata(%{})
      assert result.ports == []
      assert result.volumes == []
      assert result.env == []
      assert result.labels == %{}
    end
  end

  describe "inspect/1" do
    test "returns the transport failure for an unreachable registry" do
      # Asserting only `{:error, _}` is what let this pass while never reaching
      # localhost at all: the ref used to route to Docker Hub, and the real HTTPS
      # request failed for its own unrelated reasons.
      log =
        capture_log(fn ->
          assert {:error, {:unreachable, _}} =
                   ImageInspector.inspect("localhost:1/nonexistent:latest")
        end)

      assert log =~ "[ImageInspector] Failed to inspect localhost:1/nonexistent:latest"
    end

    test "walks challenge, token, manifest and config blob to build the metadata map" do
      registry =
        FakeRegistry.start(%{
          "library/alpine" => %{
            manifests: %{
              "latest" => %{
                digest: "sha256:m",
                body: %{"config" => %{"digest" => "sha256:abc123"}}
              }
            },
            blobs: %{
              "sha256:abc123" => %{
                "config" => %{
                  "ExposedPorts" => %{"80/tcp" => %{}, "53/udp" => %{}},
                  "Volumes" => %{"/data" => %{}},
                  "Env" => ["APP_PORT=8080", "NODE_ENV=production", "PATH=/usr/bin"],
                  "Labels" => %{"maintainer" => "test"}
                }
              }
            }
          }
        })

      capture_log(fn ->
        assert {:ok, result} = ImageInspector.inspect("#{registry.host}/library/alpine:latest")

        assert [%{"internal" => "53", "protocol" => "udp"}, %{"internal" => "80"}] =
                 Enum.sort_by(result.ports, & &1["internal"])

        assert [%{"path" => "/data"}] = result.volumes

        # PATH is a system variable and is dropped on the way out.
        assert [
                 %{"key" => "APP_PORT", "value" => "8080"},
                 %{"key" => "NODE_ENV", "value" => "production"}
               ] = result.env

        assert result.labels == %{"maintainer" => "test"}
      end)

      assert_received {:registry_request, "GET", "/token",
                       %{"scope" => "repository:library/alpine:pull"}, _}

      bearer = "Bearer " <> FakeRegistry.token()

      assert_received {:registry_request, "GET", "/v2/library/alpine/manifests/latest", _,
                       ^bearer}
    end

    test "resolves a manifest list to the linux/amd64 image" do
      registry =
        FakeRegistry.start(%{
          "team/app" => %{
            manifests: %{
              "v1" => %{
                digest: "sha256:index",
                body: %{
                  "manifests" => [
                    %{
                      "digest" => "sha256:arm",
                      "platform" => %{"architecture" => "arm64", "os" => "linux"}
                    },
                    %{
                      "digest" => "sha256:amd",
                      "platform" => %{"architecture" => "amd64", "os" => "linux"}
                    }
                  ]
                }
              },
              "sha256:amd" => %{
                digest: "sha256:amd",
                body: %{"config" => %{"digest" => "sha256:cfg"}}
              }
            },
            blobs: %{"sha256:cfg" => %{"config" => %{"ExposedPorts" => %{"9000/tcp" => %{}}}}}
          }
        })

      capture_log(fn ->
        assert {:ok, %{ports: [%{"internal" => "9000"}]}} =
                 ImageInspector.inspect("#{registry.host}/team/app:v1")
      end)

      # The arm64 entry is listed first, so reaching the amd64 digest is a choice.
      assert_received {:registry_request, "GET", "/v2/team/app/manifests/sha256:amd", _, _}
      refute_received {:registry_request, _, "/v2/team/app/manifests/sha256:arm", _, _}
    end
  end
end
