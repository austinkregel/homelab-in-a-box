defmodule Homelab.Infrastructure.SystemImagePullFailureTest do
  @moduledoc """
  A system container whose image pull fails is not created: the caller gets the pull's
  error, and nothing is created from whatever copy of the image the host holds.
  """

  use ExUnit.Case, async: true

  import Mox

  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.Htpasswd

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  @failure {:pull_failed, "filesystem layer verification failed for digest sha256:4bf2"}

  test "provision_service/1 returns the pull error and creates no container" do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/networks/homelab-iab-internal", _opts -> {:ok, %{}}
      "/containers/homelab-pihole/json", _opts -> {:error, {:not_found, %{}}}
    end)

    expect(Homelab.Mocks.DockerClient, :post_stream, fn
      "/images/create?fromImage=pihole/pihole:latest", _opts -> {:error, @failure}
    end)

    expect(Homelab.Mocks.DockerClient, :post, 0, fn _path, _body, _opts -> {:ok, %{}} end)

    assert {:error, {:pull_failed, "pihole/pihole:latest", @failure}} =
             Infrastructure.provision_service("pihole")
  end

  test "Htpasswd.generate/2 returns the pull error and creates no container" do
    expect(Homelab.Mocks.DockerClient, :post_stream, fn
      "/images/create?fromImage=httpd:2", _opts -> {:error, @failure}
    end)

    expect(Homelab.Mocks.DockerClient, :post, 0, fn _path, _body, _opts -> {:ok, %{}} end)

    assert {:error, {:pull_failed, "httpd:2", @failure}} = Htpasswd.generate("admin", "secret")
  end
end
