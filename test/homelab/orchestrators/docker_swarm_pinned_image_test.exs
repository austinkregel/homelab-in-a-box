defmodule Homelab.Orchestrators.DockerSwarmPinnedImageTest do
  @moduledoc """
  The image a Swarm service runs is the one the release pulled.

  Swarm does not resolve a tag to a digest when a service is created or updated over the
  API (moby daemon/cluster/services.go does so only for API versions below 1.30), so a
  service posted with `name:tag` has every node pull that tag when it starts a task, and
  run whatever the registry serves at that moment. A deploy posts `name:tag@sha256:…`
  instead, with the digest the pull reported, and a release's deploy posts the reference
  its `:pull_image` step returned, without pulling again.
  """

  use ExUnit.Case, async: true

  import Mox

  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.SwarmDouble

  @digest SwarmDouble.digest()
  @other "sha256:0000000000000000000000000000000000000000000000000000000000000001"

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    test = self()

    stub(Homelab.Mocks.DockerClient, :post_stream, fn path, opts ->
      send(test, {:pulled, path})
      SwarmDouble.pull().(path, opts)
    end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

      "/networks/" <> _, _opts ->
        {:ok, %{"Driver" => "overlay"}}

      "/images/" <> _, _opts ->
        {:ok, %{"Id" => Process.get(:image_id, @other)}}
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      send(test, {:posted, path, body})
      {:ok, %{"ID" => "svc1"}}
    end)

    :ok
  end

  defp spec(overrides \\ %{}) do
    Map.merge(
      %{
        service_name: "homelab_dev_app",
        image: "nginx:1.27",
        env: %{},
        volumes: [],
        ports: [],
        network: "homelab_tenant_dev",
        labels: %{"homelab.managed" => "true"},
        replicas: 1,
        memory_limit: 536_870_912,
        cpu_limit: 512_000_000,
        tenant_id: "1",
        deployment_id: "1"
      },
      overrides
    )
  end

  defp created_image do
    assert_received {:posted, "/services/create", body}
    get_in(body, ["TaskTemplate", "ContainerSpec", "Image"])
  end

  describe "pull/1" do
    test "returns the image pinned to the digest the pull reported" do
      assert {:ok, "nginx:1.27@" <> @digest} = DockerSwarm.pull(spec())
    end

    test "fails when the pull reported no digest" do
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      assert {:error, {:pull_reported_no_digest, "nginx:1.27"}} = DockerSwarm.pull(spec())
    end

    test "fails when the pull reported more than one digest" do
      stub(Homelab.Mocks.DockerClient, :post_stream, fn path, opts ->
        :ok = SwarmDouble.pull().(path, opts)
        SwarmDouble.pull(@other).(path, opts)
      end)

      assert {:error, {:pull_reported_digests, "nginx:1.27", [@digest, @other]}} =
               DockerSwarm.pull(spec())
    end

    test "keeps a digest the image names when the pull resolved that one" do
      image = "nginx:1.27@" <> @digest
      assert {:ok, ^image} = DockerSwarm.pull(spec(%{image: image}))
    end

    test "fails when the image names a digest other than the one pulled" do
      image = "nginx:1.27@" <> @other

      assert {:error, {:pulled_digest_differs, ^image, @other, @digest}} =
               DockerSwarm.pull(spec(%{image: image}))
    end

    test "an error the daemon reports inside the pull stream fails the pull" do
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts ->
        {:error, {:pull_failed, "manifest unknown"}}
      end)

      assert {:error, {:pull_failed, "nginx:1.27", {:pull_failed, "manifest unknown"}}} =
               DockerSwarm.pull(spec())
    end

    test "a local build has no digest and is named by its id" do
      Process.put(:image_id, @other)

      assert {:ok, @other} = DockerSwarm.pull(spec(%{image: "homelab-built/tool:v1"}))
      refute_received {:pulled, _path}
    end
  end

  describe "deploy/1 with the release's pulled image" do
    test "creates the service on the pinned reference, without pulling again" do
      assert {:ok, "svc1"} =
               DockerSwarm.deploy(spec(%{image_id: "nginx:1.27@" <> @digest}))

      assert created_image() == "nginx:1.27@" <> @digest
      refute_received {:pulled, _path}
    end

    test "refuses a pinned reference of another image" do
      pinned = "nginx:1.26@" <> @digest

      assert {:error, {:spec_image_not_pulled, "nginx:1.27", ^pinned}} =
               DockerSwarm.deploy(spec(%{image_id: pinned}))

      refute_received {:posted, _path, _body}
    end

    test "an image with no registry is posted by name once the host still holds that id" do
      Process.put(:image_id, @other)

      assert {:ok, "svc1"} =
               DockerSwarm.deploy(spec(%{image: "homelab-built/tool:v1", image_id: @other}))

      assert created_image() == "homelab-built/tool:v1"
    end

    test "an image with no registry that changed since the pull is refused" do
      Process.put(:image_id, @digest)

      assert {:error, {:image_changed_since_pull, "homelab-built/tool:v1", @other, @digest}} =
               DockerSwarm.deploy(spec(%{image: "homelab-built/tool:v1", image_id: @other}))

      refute_received {:posted, _path, _body}
    end
  end

  describe "deploy/1 without a pulled image" do
    test "pulls and creates the service on the digest the pull reported" do
      assert {:ok, "svc1"} = DockerSwarm.deploy(spec())

      assert_received {:pulled, "/images/create?fromImage=nginx:1.27"}
      assert created_image() == "nginx:1.27@" <> @digest
    end

    test "a pull that reported no digest creates nothing" do
      stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)

      assert {:error, {:pull_reported_no_digest, "nginx:1.27"}} = DockerSwarm.deploy(spec())
      refute_received {:posted, _path, _body}
    end
  end

  describe "the service as listed" do
    setup do
      service = %{
        "ID" => "svc1",
        "Spec" => %{
          "Name" => "homelab_dev_app",
          "Labels" => %{"homelab.managed" => "true"},
          "TaskTemplate" => %{"ContainerSpec" => %{"Image" => "nginx:1.27@" <> @digest}},
          "Mode" => %{"Replicated" => %{"Replicas" => 1}}
        }
      }

      task = %{
        "ID" => "t1",
        "ServiceID" => "svc1",
        "Slot" => 1,
        "DesiredState" => "running",
        "Status" => %{"State" => "running", "Timestamp" => "2026-12-17T20:00:01Z"},
        "CreatedAt" => "2026-12-17T20:00:00Z"
      }

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/services/svc1", _opts -> {:ok, service}
        "/services?" <> _, _opts -> {:ok, [service]}
        "/tasks?" <> _, _opts -> {:ok, [task]}
      end)

      :ok
    end

    test "get_service shows the image the deployment names, without the digest" do
      assert {:ok, %{image: "nginx:1.27"}} = DockerSwarm.get_service("svc1")
    end

    test "list_services shows the image the deployment names, without the digest" do
      assert {:ok, [%{image: "nginx:1.27"}]} = DockerSwarm.list_services()
    end
  end
end
