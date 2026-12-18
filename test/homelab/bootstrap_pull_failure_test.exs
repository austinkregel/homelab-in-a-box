defmodule Homelab.BootstrapPullFailureTest do
  @moduledoc """
  Bootstrap's Postgres images are pulled through the stream that reports a failed pull,
  and a failed pull stops bootstrap with that failure before any container is created.
  """

  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Homelab.Bootstrap

  setup :verify_on_exit!

  @failure {:pull_failed, "toomanyrequests: You have reached your pull rate limit."}

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    original_repo = Application.get_env(:homelab, Homelab.Repo)
    original_oban = Application.get_env(:homelab, Homelab.ObanRepo)
    original_hostname = System.get_env("HOSTNAME")
    original_secrets_dir = System.get_env("HOMELAB_SECRETS_DIR")
    # No own-container id, so bootstrap makes no network-join call.
    System.delete_env("HOSTNAME")

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listen)

    secrets_dir =
      Path.join(System.tmp_dir!(), "hiab-bootstrap-pull-#{System.unique_integer([:positive])}")

    System.put_env("HOMELAB_SECRETS_DIR", secrets_dir)
    Application.put_env(:homelab, :provision_database, true)
    Application.put_env(:homelab, :bootstrap_wait, attempts: 1, interval_ms: 0)
    Application.put_env(:homelab, :bootstrap_tcp_target, {~c"localhost", port})

    on_exit(fn ->
      Application.put_env(:homelab, Homelab.Repo, original_repo)
      Application.put_env(:homelab, Homelab.ObanRepo, original_oban)
      if original_hostname, do: System.put_env("HOSTNAME", original_hostname)
      Application.delete_env(:homelab, :provision_database)
      Application.delete_env(:homelab, :bootstrap_wait)
      Application.delete_env(:homelab, :bootstrap_tcp_target)

      if original_secrets_dir,
        do: System.put_env("HOMELAB_SECRETS_DIR", original_secrets_dir),
        else: System.delete_env("HOMELAB_SECRETS_DIR")

      File.rm_rf(secrets_dir)
      :gen_tcp.close(listen)
    end)

    test = self()

    stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
      send(test, {:post, path})
      {:ok, %{"Id" => "created"}}
    end)

    :ok
  end

  test "a failed Postgres pull stops bootstrap with the pull's failure" do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/networks/homelab-iab-internal", _ -> {:ok, %{"Containers" => %{}}}
      "/volumes/" <> _, _ -> {:ok, %{}}
      "/containers/homelab-iab-postgres/json", _ -> {:error, {:not_found, ""}}
    end)

    expect(Homelab.Mocks.DockerClient, :post_stream, fn
      "/images/create?fromImage=timescale/timescaledb&tag=2.17.2-pg17", _opts ->
        {:error, @failure}
    end)

    capture_log(fn ->
      assert {:error, {:pull_failed, "timescale/timescaledb:2.17.2-pg17", @failure}} =
               Bootstrap.ensure_infrastructure()
    end)

    refute_received {:post, "/containers/create" <> _}
  end

  test "a failed Oban Postgres pull stops bootstrap with the pull's failure" do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/networks/homelab-iab-internal", _ ->
        {:ok, %{"Containers" => %{}}}

      "/volumes/" <> _, _ ->
        {:ok, %{}}

      "/containers/homelab-iab-postgres/json", _ ->
        {:ok, %{"State" => %{"Running" => true, "Health" => %{"Status" => "healthy"}}}}

      "/containers/homelab-iab-oban-postgres/json", _ ->
        {:error, {:not_found, ""}}
    end)

    expect(Homelab.Mocks.DockerClient, :post_stream, fn
      "/images/create?fromImage=postgres&tag=17-alpine", _opts -> {:error, @failure}
    end)

    capture_log(fn ->
      assert {:error, {:pull_failed, "postgres:17-alpine", @failure}} =
               Bootstrap.ensure_infrastructure()
    end)

    refute_received {:post, "/containers/create" <> _}
  end
end
