defmodule Homelab.Backups.Targets.S3DaemonTest do
  @moduledoc """
  The S3 target against a server that checks the signature of every request, which
  `Homelab.FakeS3` does not (`:integration`; see `Homelab.SwarmTestDaemon`). It runs on the
  test daemon with a published port, and is reached at the daemon's own address.
  """
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 180_000

  alias Homelab.Backups.Targets.S3
  alias Homelab.Docker.Client
  alias Homelab.SwarmTestDaemon

  @image "versity/versitygw:v1.12.0"
  @port 7070
  @access_key "hiab-test"
  @secret "a secret of the test"
  @bucket "backups"

  setup do
    SwarmTestDaemon.use!()
    assert {:ok, %{"Swarm" => %{"NodeAddr" => address}}} = Client.get("/info")

    config = %{
      endpoint: start!(address),
      bucket: @bucket,
      region: "us-east-1",
      access_key_id: @access_key,
      secret_access_key: @secret,
      retry: false
    }

    assert %{status: 200} = request!(config, :put, "")
    %{config: config}
  end

  defp start!(address) do
    SwarmTestDaemon.pull!(@image)

    id =
      SwarmTestDaemon.create_container!("hiabtest-s3-#{System.unique_integer([:positive])}", %{
        "Image" => @image,
        "Cmd" => ["posix", "/data"],
        "Env" => ["ROOT_ACCESS_KEY=#{@access_key}", "ROOT_SECRET_KEY=#{@secret}"],
        "Volumes" => %{"/data" => %{}},
        "ExposedPorts" => %{"#{@port}/tcp" => %{}},
        "HostConfig" => %{"PortBindings" => %{"#{@port}/tcp" => [%{"HostPort" => ""}]}}
      })

    assert {:ok, _} = Client.post("/containers/#{id}/start")

    assert {:ok, %{"NetworkSettings" => %{"Ports" => ports}}} =
             Client.get("/containers/#{id}/json")

    [%{"HostPort" => port} | _] = Map.fetch!(ports, "#{@port}/tcp")
    url = "http://#{address}:#{port}"

    # Whatever it answers, it is up.
    assert %Req.Response{} =
             Req.get!(url,
               retry: :transient,
               retry_delay: 500,
               max_retries: 60,
               retry_log_level: false
             )

    url
  end

  defp request!(config, method, query) do
    Req.request!(
      method: method,
      url: "#{config.endpoint}/#{config.bucket}#{query}",
      decode_body: false,
      retry: false,
      aws_sigv4: [
        access_key_id: config.access_key_id,
        secret_access_key: config.secret_access_key,
        region: config.region,
        service: :s3
      ]
    )
  end

  defp write!(config, key, data) do
    {:ok, handle} = S3.open(config, key)
    {:ok, handle} = S3.write(handle, data)
    {:ok, _} = S3.close(handle)
  end

  test "what is written under a prefix is listed and read there, and cut-off uploads end", ctx do
    for prefix <- ["", "hiab", "my backups", "a+b", "a&b=c", "100%", "ünï/日本"] do
      config = Map.put(ctx.config, :prefix, prefix)
      write!(config, "notes/1", "data")

      assert S3.list(config, "notes/") == {:ok, [%{key: "notes/1", bytes: 4}]}, inspect(prefix)
      assert {:ok, frames} = S3.read_stream(config, "notes/1", frame_size: 100)
      assert Enum.join(frames) == "data"

      {:ok, _cut_off} = S3.open(config, "notes/2")
      assert request!(config, :get, "?uploads=").body =~ "<UploadId>"
      assert S3.discard(config, "notes/2") == :ok, inspect(prefix)
      refute request!(config, :get, "?uploads=").body =~ "<UploadId>"

      assert S3.delete(config, "notes/1") == :ok
      assert S3.list(config, "") == {:ok, []}
    end
  end
end
