defmodule Homelab.Observability.ReplacedAppsTest do
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Mocks.DockerClient
  alias Homelab.Observability.ReplacedApps

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    :ok
  end

  defp daemon(answers) do
    stub(DockerClient, :get, fn path, _ ->
      Map.get(answers, path, {:error, {:not_found, path}})
    end)
  end

  defp usage(sizes) do
    {:ok,
     %{
       "Volumes" =>
         for {name, size} <- sizes do
           %{"Name" => name, "UsageData" => %{"Size" => size, "RefCount" => 1}}
         end
     }}
  end

  defp app(volumes, attrs \\ %{}) do
    attrs = Map.new(attrs)

    insert(
      :deployment,
      Map.merge(
        %{
          app_template: insert(:app_template, name: "VictoriaMetrics", volumes: []),
          volumes_override: volumes,
          domain: nil
        },
        attrs
      )
    )
  end

  defp volume(path, source, more \\ %{}),
    do: Map.merge(%{"container_path" => path, "type" => "volume", "source" => source}, more)

  test "names each volume that goes with its size and what stays" do
    app =
      app(
        [
          volume("/storage", "vmdata"),
          volume("/unused", "never-made"),
          volume("/shared", "shared"),
          %{"container_path" => "/etc/vm", "type" => "bind", "source" => "/srv/vm"}
        ],
        domain: "vm.example.test",
        additional_domains: [%{"host" => "metrics.example.test"}]
      )

    app([volume("/s", "shared")])

    daemon(%{
      "/system/df" => usage(%{"vmdata" => 5_000, "shared" => 1}),
      "/volumes/vmdata" => {:ok, %{"Options" => nil}}
    })

    assert {:ok, [replaced]} = ReplacedApps.read([app])

    assert replaced == %{
             id: app.id,
             name: "VictoriaMetrics",
             volumes: [
               %{name: "never-made", size: nil, folder: nil, backed_up_at: nil},
               %{name: "vmdata", size: 5_000, folder: nil, backed_up_at: nil}
             ],
             stays: ["shared", "/srv/vm"],
             addresses: ["vm.example.test", "metrics.example.test"]
           }
  end

  # `docker volume create -o type=none -o o=bind -o device=/tank/vm`
  test "says which folder holds the files of a volume made of one" do
    app = app([volume("/storage", "vmdata")])

    daemon(%{
      "/system/df" => usage(%{}),
      "/volumes/vmdata" =>
        {:ok, %{"Options" => %{"device" => "/tank/vm", "o" => "bind", "type" => "none"}}}
    })

    assert {:ok, [%{volumes: [%{folder: "/tank/vm"}]}]} = ReplacedApps.read([app])
  end

  test "says when the newest backup holding a volume was made" do
    app = app([volume("/storage", "vmdata"), volume("/cache", "cache")])
    at = ~U[2026-12-18 04:00:00Z]

    insert(:backup_job,
      deployment: app,
      status: :completed,
      completed_at: at,
      snapshot_id: "s1",
      manifest: Homelab.Factory.backup_manifest(app, ["/storage"])
    )

    daemon(%{
      "/system/df" => usage(%{}),
      "/volumes/vmdata" => {:ok, %{}},
      "/volumes/cache" => {:ok, %{}}
    })

    assert {:ok, [%{volumes: volumes}]} = ReplacedApps.read([app])
    assert [%{name: "cache", backed_up_at: nil}, %{name: "vmdata", backed_up_at: ^at}] = volumes
  end

  test "a daemon that did not count sizes leaves them unknown" do
    app = app([volume("/storage", "vmdata")])
    daemon(%{"/system/df" => {:error, :timeout}, "/volumes/vmdata" => {:ok, %{}}})

    assert {:ok, [%{volumes: [%{name: "vmdata", size: nil}]}]} = ReplacedApps.read([app])
  end

  # Whether a folder keeps the files is not something to leave out.
  test "a daemon that does not say what a volume is made of is an error" do
    app = app([volume("/storage", "vmdata")])
    daemon(%{"/system/df" => usage(%{}), "/volumes/vmdata" => {:error, :timeout}})

    assert ReplacedApps.read([app]) == {:error, :timeout}
  end
end
