defmodule Homelab.Infrastructure.HtpasswdCleanupTest do
  @moduledoc """
  The throwaway `httpd:2` container `Htpasswd.generate/2` runs carries the registry
  password on its command line, readable with `docker inspect` for as long as the
  container exists. It is removed whether or not the hash was produced, and a removal
  that fails is reported rather than leaving the password on the host unannounced.
  """

  use ExUnit.Case, async: true

  import Mox

  alias Homelab.Infrastructure.Htpasswd

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    :ok
  end

  @line "bob:$2y$05$abcdefghijklmnopqrstuv"

  defp stub_run(opts) do
    stub(Homelab.Mocks.DockerClient, :post, fn
      "/containers/create", _body, _opts ->
        {:ok, %{"Id" => "htp"}}

      "/containers/htp/start", _body, _opts ->
        Keyword.get(opts, :start, {:ok, %{}})

      "/containers/htp/wait", _body, _opts ->
        Keyword.get(opts, :wait, {:ok, %{"StatusCode" => 0}})
    end)

    stub(Homelab.Mocks.DockerClient, :get, fn "/containers/htp/logs" <> _, _opts ->
      Keyword.get(opts, :logs, {:ok, <<1, 0, 0, 0, byte_size(@line)::32>> <> @line})
    end)
  end

  test "the container is removed once the hash is read" do
    stub_run([])

    expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/htp?force=true", _opts ->
      {:ok, %{}}
    end)

    assert {:ok, @line} = Htpasswd.generate("bob", "s3cret")
  end

  test "a container that does not start is removed, and the start's error returned" do
    stub_run(start: {:error, {:http_error, 500, %{"message" => "no space left on device"}}})

    expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/htp?force=true", _opts ->
      {:ok, %{}}
    end)

    assert {:error, {:http_error, 500, %{"message" => "no space left on device"}}} =
             Htpasswd.generate("bob", "s3cret")
  end

  test "a container whose logs cannot be read is removed" do
    stub_run(logs: {:error, {:connection_error, :timeout}})

    expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/htp?force=true", _opts ->
      {:ok, %{}}
    end)

    assert {:error, {:connection_error, :timeout}} = Htpasswd.generate("bob", "s3cret")
  end

  test "a container that cannot be removed is an error naming it" do
    stub_run([])

    expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/htp?force=true", _opts ->
      {:error, {:http_error, 500, %{"message" => "device or resource busy"}}}
    end)

    assert {:error,
            {:htpasswd_container_not_removed, "htp",
             {:http_error, 500, %{"message" => "device or resource busy"}}}} =
             Htpasswd.generate("bob", "s3cret")
  end

  test "a failed run whose container cannot be removed reports both" do
    stub_run(wait: {:error, {:connection_error, :timeout}})

    expect(Homelab.Mocks.DockerClient, :delete, fn "/containers/htp?force=true", _opts ->
      {:error, {:http_error, 500, %{"message" => "device or resource busy"}}}
    end)

    assert {:error,
            {:htpasswd_container_not_removed, "htp",
             {:http_error, 500, %{"message" => "device or resource busy"}},
             {:connection_error, :timeout}}} = Htpasswd.generate("bob", "s3cret")
  end
end
