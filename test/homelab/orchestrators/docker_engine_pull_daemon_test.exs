defmodule Homelab.Orchestrators.DockerEnginePullDaemonTest do
  @moduledoc """
  An Engine pull that the daemon fails inside its 200 stream, against a real daemon
  (`:integration`; see `Homelab.SwarmTestDaemon`).

  A registry on the daemon serves `repo:1`, whose layer blobs have been overwritten, so
  the daemon fetches the manifest, starts the pull, and then reports
  "filesystem layer verification failed" as a line in the stream. The daemon still holds
  the previous `repo:1`, as it does when a deployment is updated to a new image.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag timeout: 180_000

  alias Homelab.Docker.{Client, Image}
  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.SwarmTestDaemon

  @previous "alpine:3"
  @next "busybox:1.36"

  setup do
    SwarmTestDaemon.use!()
    name = "hiabtest#{System.unique_integer([:positive])}"
    port = 15_000 + rem(System.unique_integer([:positive]), 10_000)
    repo = "localhost:#{port}/#{name}"

    Enum.each([@previous, @next, "registry:2"], &SwarmTestDaemon.pull!/1)
    volume = volume!("#{name}-registry-data")
    registry!(name, port, volume)

    # The registry serves `@next` as repo:1; the daemon's repo:1 is `@previous`, and it
    # holds none of `@next`'s layers, so a pull of repo:1 has to download them.
    {:ok, next_id} = Image.id(@next)
    assert {:ok, _} = Client.post("/images/#{@next}/tag?repo=#{repo}&tag=1")
    assert :ok = Client.push("#{repo}:1", headers: [{"x-registry-auth", "e30="}])
    assert {:ok, _} = Client.post("/images/#{@previous}/tag?repo=#{repo}&tag=1")
    assert {:ok, _} = Client.delete("/images/#{next_id}?force=true")

    corrupt_layers!(name, volume)

    {:ok, previous_id} = Image.id(@previous)
    %{image: "#{repo}:1", previous_id: previous_id}
  end

  # Removed after the containers that mount it: `on_exit` callbacks run in reverse.
  defp volume!(name) do
    url = System.fetch_env!("HOMELAB_TEST_DOCKER_URL")
    assert {:ok, %{"Name" => ^name}} = Client.post("/volumes/create", %{"Name" => name})

    on_exit(fn ->
      assert {:ok, %Req.Response{status: status}} =
               Req.delete("#{url}/volumes/#{name}", retry: false)

      assert status in [204, 404]
    end)

    name
  end

  defp registry!(name, port, volume) do
    registry =
      SwarmTestDaemon.create_container!("#{name}-registry", %{
        "Image" => "registry:2",
        "ExposedPorts" => %{"5000/tcp" => %{}},
        "HostConfig" => %{
          "PortBindings" => %{"5000/tcp" => [%{"HostPort" => "#{port}"}]},
          "Mounts" => [%{"Type" => "volume", "Source" => volume, "Target" => "/var/lib/registry"}]
        }
      })

    assert {:ok, _} = Client.post("/containers/#{registry}/start")

    run!("#{name}-probe", ["until wget -q -O- http://localhost:#{port}/v2/; do sleep 0.2; done"],
      network_mode: "host"
    )
  end

  # Overwrites every gzip blob (a layer) in the registry's store with zeros of the same
  # size. The registry still serves it, and the daemon rejects it once downloaded.
  defp corrupt_layers!(name, volume) do
    run!(
      "#{name}-corrupt",
      [
        """
        n=0
        for f in /registry/docker/registry/v2/blobs/sha256/*/*/data; do
          if [ "$(head -c2 "$f" | od -An -tx1 | tr -d ' \\n')" = "1f8b" ]; then
            head -c "$(stat -c %s "$f")" /dev/zero > "$f.zero" && mv "$f.zero" "$f" && n=$((n+1))
          fi
        done
        [ "$n" -gt 0 ]
        """
      ],
      mounts: [%{"Type" => "volume", "Source" => volume, "Target" => "/registry"}]
    )
  end

  defp run!(name, [script], opts) do
    container =
      SwarmTestDaemon.create_container!(name, %{
        "Image" => @previous,
        "Cmd" => ["sh", "-c", script],
        "HostConfig" => %{
          "NetworkMode" => Keyword.get(opts, :network_mode, "default"),
          "Mounts" => Keyword.get(opts, :mounts, [])
        }
      })

    assert {:ok, _} = Client.post("/containers/#{container}/start")
    assert {:ok, %{"StatusCode" => 0}} = Client.post("/containers/#{container}/wait")
  end

  test "DockerEngine.pull/1 fails with the daemon's error, and the tag keeps the previous image",
       %{image: image, previous_id: previous_id} do
    assert {:error, {:pull_failed, ^image, {:pull_failed, message}}} =
             DockerEngine.pull(%{image: image, image_source: :registry})

    assert message =~ "filesystem layer verification failed"
    assert {:ok, ^previous_id} = Image.id(image)
  end

  test "a pull made without on_event fails with the daemon's error", %{image: image} do
    assert {:error, {:pull_failed, message}} =
             Client.post_stream("/images/create?fromImage=#{URI.encode(image)}")

    assert message =~ "filesystem layer verification failed"
  end
end
