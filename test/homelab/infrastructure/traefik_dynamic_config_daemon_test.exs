defmodule Homelab.Infrastructure.TraefikDynamicConfigDaemonTest do
  @moduledoc """
  Writing Traefik's config files against a real Docker daemon (`:integration`; see
  `Homelab.SwarmTestDaemon`). Never point it at a daemon that runs anything else: the test
  creates and removes `homelab-traefik` on it.

  An `alpine` container named `homelab-traefik` stands in for Traefik: only its name and its
  `/dynamic` directory are used.
  """

  use Homelab.DataCase, async: false

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: 300_000

  alias Homelab.Docker.Client
  alias Homelab.Infrastructure
  alias Homelab.SwarmTestDaemon

  @writers [
    ensure_hold_ingress: "hold.yml",
    ensure_self_ingress: "homelab.yml",
    ensure_internal_tls_transport: "internal-tls.yml",
    ensure_postgres_tls_options: "postgres-tls.yml"
  ]

  # A time no write of this test can have.
  @long_ago 1_000_000_000

  setup do
    SwarmTestDaemon.use!()

    previous = Application.fetch_env(:homelab, :self_service_url)
    Application.put_env(:homelab, :self_service_url, "http://homelab-iab:4000")

    on_exit(fn ->
      case previous do
        {:ok, url} -> Application.put_env(:homelab, :self_service_url, url)
        :error -> Application.delete_env(:homelab, :self_service_url)
      end
    end)

    SwarmTestDaemon.pull!("alpine:3")

    id =
      SwarmTestDaemon.create_container!("homelab-traefik", %{
        "Image" => "alpine:3",
        "Cmd" => ["sleep", "3600"],
        "Volumes" => %{"/dynamic" => %{}},
        "HostConfig" => %{"AutoRemove" => true}
      })

    assert {:ok, _} = Client.post("/containers/#{id}/start")
    :ok
  end

  for {writer, file} <- @writers do
    test "#{writer}/0 writes #{file} when it is missing or different, and only then" do
      assert :ok = apply(Infrastructure, unquote(writer), [])
      {content, _written_at} = read(unquote(file))

      put(unquote(file), content)
      assert :ok = apply(Infrastructure, unquote(writer), [])
      assert {^content, @long_ago} = read(unquote(file))

      put(unquote(file), "http: {}\n")
      assert :ok = apply(Infrastructure, unquote(writer), [])
      assert {^content, written_at} = read(unquote(file))
      refute written_at == @long_ago
    end
  end

  defp read(file) do
    assert {:ok, tar} = Client.get("/containers/homelab-traefik/archive?path=/dynamic/#{file}")
    assert {:ok, [{_name, content}]} = :erl_tar.extract({:binary, tar}, [:memory])

    assert {:ok, [{_name, :regular, _size, mtime, _mode, _uid, _gid}]} =
             :erl_tar.table({:binary, tar}, [:verbose])

    {content, mtime}
  end

  defp put(file, content) do
    path = Path.join(System.tmp_dir!(), "dynamic-config-#{System.unique_integer([:positive])}")
    {:ok, tar} = :erl_tar.open(path, [:write])
    :ok = :erl_tar.add(tar, content, to_charlist(file), mtime: @long_ago)
    :ok = :erl_tar.close(tar)

    on_exit(fn -> File.rm(path) end)
    assert :ok = Client.upload_archive("homelab-traefik", "/dynamic", File.read!(path))
  end
end
