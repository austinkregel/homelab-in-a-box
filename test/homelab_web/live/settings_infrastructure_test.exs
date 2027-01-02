defmodule HomelabWeb.SettingsInfrastructureTest do
  # The Infrastructure section of Settings, as the design system renders it: its groups in
  # order, the Docker Engine daemon facts or the Swarm cluster levers depending on the
  # selected orchestrator, the choices that save on click, the storage roots in the one
  # settings form, and the Danger group with the orphan sweep and the orphan table.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Docker.{HostRoutesStub, Network}
  alias Homelab.Services.Reconciler
  alias Homelab.Settings
  alias HomelabWeb.DaisyClasses

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker_engine" end)
    |> stub(:display_name, fn -> "Docker Engine" end)
    |> stub(:description, fn -> "Standalone containers" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    prev_client = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

    on_exit(fn ->
      if prev_client,
        do: Application.put_env(:homelab, :docker_client, prev_client),
        else: Application.delete_env(:homelab, :docker_client)

      Enum.each(
        ~w(orchestrator gateway reconciler_sweep_mode adoption_root managed_root network_range),
        &Settings.evict/1
      )

      Application.delete_env(:homelab, :adoption_root)
      Application.delete_env(:homelab, :managed_root)
    end)

    :ok
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=infrastructure")
    view
  end

  # The rendered section, which must carry no daisyUI.
  defp section_html(view) do
    html = view |> element("[id^='settings-section-']") |> render()
    assert DaisyClasses.find(html) == [], "daisyUI: #{inspect(DaisyClasses.find(html))}"
    html
  end

  defp group_ids(view) do
    view
    |> section_html()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("section.hl-group")
    |> LazyHTML.attribute("id")
  end

  defp engine_info(overrides \\ %{}) do
    Map.merge(
      %{
        "ServerVersion" => "27.3.1",
        "Driver" => "overlay2",
        "CgroupDriver" => "systemd",
        "CgroupVersion" => "2",
        "LoggingDriver" => "json-file",
        "LiveRestoreEnabled" => false,
        "DockerRootDir" => "/var/lib/docker",
        "NCPU" => 8,
        "MemTotal" => 33_567_182_848,
        "Containers" => 41,
        "ContainersRunning" => 37,
        "Images" => 38,
        "OperatingSystem" => "Ubuntu 24.04.1 LTS",
        "Warnings" => [],
        "Swarm" => %{"LocalNodeState" => "inactive"}
      },
      overrides
    )
  end

  defp stub_engine(info, networks \\ []) do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _ -> {:ok, info}
      "/version", _ -> {:ok, %{"Version" => "27.3.1"}}
      "/containers/json?all=true" <> _filters, _ -> {:ok, []}
      "/services", _ -> {:ok, []}
      "/networks", _ -> {:ok, networks}
      _, _ -> {:error, {:not_found, %{}}}
    end)
  end

  defp swarm_spec do
    %{
      "Name" => "default",
      "Orchestration" => %{"TaskHistoryRetentionLimit" => 5},
      "Raft" => %{
        "ElectionTick" => 10,
        "HeartbeatTick" => 1,
        "SnapshotInterval" => 10_000,
        "LogEntriesForSlowFollowers" => 500
      },
      "Dispatcher" => %{"HeartbeatPeriod" => 5_000_000_000},
      "CAConfig" => %{"NodeCertExpiry" => 7_776_000_000_000_000},
      "EncryptionConfig" => %{"AutoLockManagers" => false},
      "TaskDefaults" => %{}
    }
  end

  defp stub_swarm(info_swarm, cluster \\ %{}) do
    stub(Homelab.Mocks.Orchestrator, :driver_id, fn -> "docker_swarm" end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _ ->
        {:ok, %{"ServerVersion" => "26.1.4", "Swarm" => info_swarm}}

      "/swarm", _ ->
        {:ok,
         Map.merge(
           %{
             "ID" => "swarm-abc",
             "CreatedAt" => "2024-03-01T10:00:00.000000000Z",
             "UpdatedAt" => "2024-06-01T12:30:00.000000000Z",
             "Version" => %{"Index" => 42},
             "Spec" => swarm_spec()
           },
           cluster
         )}

      "/version", _ ->
        {:ok, %{"Version" => "26.1.4"}}

      "/containers/json?all=true" <> _filters, _ ->
        {:ok, []}

      "/services", _ ->
        {:ok, []}

      _, _ ->
        {:error, {:not_found, %{}}}
    end)
  end

  @active_manager %{
    "LocalNodeState" => "active",
    "ControlAvailable" => true,
    "NodeID" => "node-1",
    "Nodes" => 3,
    "Managers" => 1
  }

  describe "Docker Engine mode" do
    test "renders the board's groups in order, the daemon group second", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      assert group_ids(view) ==
               ~w(infra-docker-connection infra-network-addresses infra-daemon infra-orchestration storage-roots infra-danger)

      refute has_element?(view, "#infra-swarm")
      refute has_element?(view, "#swarm-settings")
      assert has_element?(view, "#infra-danger.hl-group-danger")
    end

    test "shows the Docker connection: socket path read-only, connected with its version",
         %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      assert has_element?(view, "#infra-socket-path input.hl-input[readonly]")
      refute has_element?(view, "#infra-socket-path input[name]")
      assert has_element?(view, "#infra-connection-state.hl-pill.hl-success", "Connected")
      assert has_element?(view, "#infra-connection .hl-setting-note", "Docker 27.3.1")
      section_html(view)
    end

    test "shows the connection as disconnected with the reason", %{conn: conn} do
      stub(Homelab.Mocks.DockerClient, :get, fn _, _ ->
        {:error, {:connection_error, :econnrefused}}
      end)

      view = open(conn)

      assert has_element?(view, "#infra-connection-state.hl-pill.hl-error", "Disconnected")
      assert has_element?(view, "#infra-connection .hl-setting-note", "econnrefused")
      section_html(view)
    end

    test "lists each daemon fact as a read-only row", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      for {id, value} <- [
            {"daemon-version", "27.3.1"},
            {"daemon-storage-driver", "overlay2"},
            {"daemon-logging-driver", "json-file"},
            {"daemon-cgroup-driver", "systemd (v2)"},
            {"daemon-cpus", "8"},
            {"daemon-memory", "31.3 GB"},
            {"daemon-containers", "37 running / 41 total"},
            {"daemon-images", "38"},
            {"daemon-os", "Ubuntu 24.04.1 LTS"},
            {"daemon-root-dir", "/var/lib/docker"}
          ] do
        assert has_element?(view, "#infra-daemon ##{id}.hl-setting .hl-setting-control", value)
      end

      refute has_element?(view, "#infra-daemon input")
      refute has_element?(view, "#daemon-warnings")
      section_html(view)
    end

    test "live restore off is a warning that says how to turn it on", %{conn: conn} do
      stub_engine(engine_info(%{"LiveRestoreEnabled" => false}))
      view = open(conn)

      assert has_element?(view, "#daemon-live-restore-state.hl-pill.hl-warning", "Off")
      assert has_element?(view, "#daemon-live-restore .hl-setting-help", "live-restore")

      assert has_element?(
               view,
               "#daemon-live-restore .hl-setting-help",
               "/etc/docker/daemon.json"
             )

      section_html(view)
    end

    test "live restore on is a success", %{conn: conn} do
      stub_engine(engine_info(%{"LiveRestoreEnabled" => true}))
      view = open(conn)

      assert has_element?(view, "#daemon-live-restore-state.hl-pill.hl-success", "On")
      refute has_element?(view, "#daemon-live-restore .hl-setting-help", "daemon.json")
      section_html(view)
    end

    test "lists the daemon's own warnings with their count", %{conn: conn} do
      stub_engine(
        engine_info(%{
          "Warnings" => ["WARNING: No swap limit support", "WARNING: bridge-nf-call-iptables"]
        })
      )

      view = open(conn)

      assert has_element?(view, "#daemon-warnings-count.hl-warning", "2 warnings")
      assert has_element?(view, "#daemon-warnings li", "No swap limit support")
      assert has_element?(view, "#daemon-warnings li", "bridge-nf-call-iptables")
      section_html(view)
    end

    test "an unreadable daemon is an error notice in the daemon group", %{conn: conn} do
      stub(Homelab.Mocks.DockerClient, :get, fn _, _ ->
        {:error, {:connection_error, :econnrefused}}
      end)

      view = open(conn)

      assert has_element?(view, "#infra-daemon #daemon-error.hl-notice.hl-error", "econnrefused")
      refute has_element?(view, "#daemon-storage-driver")
      section_html(view)
    end
  end

  describe "Swarm mode" do
    test "renders the cluster group, its levers and the locked levers before Orchestration",
         %{conn: conn} do
      stub_swarm(@active_manager)
      view = open(conn)

      assert group_ids(view) ==
               ~w(infra-docker-connection infra-swarm swarm-settings swarm-locked infra-orchestration storage-roots infra-danger)

      refute has_element?(view, "#infra-daemon")
    end

    test "shows the cluster facts read-only", %{conn: conn} do
      stub_swarm(@active_manager)
      view = open(conn)

      for {id, value} <- [
            {"swarm-nodes", "3"},
            {"swarm-managers", "1"},
            {"swarm-workers", "2"},
            {"swarm-this-node", "Manager"},
            {"swarm-docker-version", "26.1.4"},
            {"swarm-name", "default"},
            {"swarm-created", "2024-03-01 10:00"},
            {"swarm-updated", "2024-06-01 12:30"},
            {"swarm-version-index", "42"},
            {"swarm-id", "swarm-abc"}
          ] do
        assert has_element?(view, "#infra-swarm ##{id} .hl-setting-control", value)
      end

      refute has_element?(view, "#infra-swarm input")
      refute has_element?(view, "#swarm-root-rotation")
      section_html(view)
    end

    test "warns while a root CA rotation is in progress", %{conn: conn} do
      stub_swarm(@active_manager, %{"RootRotationInProgress" => true})
      view = open(conn)

      assert has_element?(view, "#infra-swarm #swarm-root-rotation.hl-notice.hl-warning")
      section_html(view)
    end

    test "each lever is a numeric input in the settings form, with Docker's default",
         %{conn: conn} do
      stub_swarm(@active_manager)
      view = open(conn)

      for {param, value} <- [
            {"task_history_retention_limit", "5"},
            {"dispatcher_heartbeat_seconds", "5"},
            {"node_cert_expiry_days", "90"}
          ] do
        assert has_element?(
                 view,
                 "#settings-form #swarm-settings #swarm-field-#{param} " <>
                   "input.hl-input[type='number'][name='swarm[#{param}]'][value='#{value}']"
               )

        assert has_element?(
                 view,
                 "#swarm-field-#{param} .hl-setting-note",
                 "Docker's default:"
               )
      end

      section_html(view)
    end

    test "a lever edit is an unsaved change in the save bar", %{conn: conn} do
      stub_swarm(@active_manager)
      view = open(conn)

      view
      |> form("#settings-form", %{"swarm" => %{"task_history_retention_limit" => "25"}})
      |> render_change()

      assert has_element?(view, "#settings-savebar", "Task history retention limit")
    end

    test "an out-of-range value marks the input invalid and shows its error", %{conn: conn} do
      stub_swarm(@active_manager)

      stub(Homelab.Mocks.DockerClient, :post, fn _, _, _ ->
        flunk("a rejected value must never reach the daemon")
      end)

      view = open(conn)

      view
      |> form("#settings-form", %{
        "swarm" => %{
          "task_history_retention_limit" => "999999",
          "dispatcher_heartbeat_seconds" => "10",
          "node_cert_expiry_days" => "30"
        }
      })
      |> render_submit()

      assert has_element?(
               view,
               "#swarm-task_history_retention_limit[aria-invalid='true'][value='999999']"
             )

      assert has_element?(
               view,
               "#swarm-task_history_retention_limit-error.hl-ink-error",
               "must be between 0 and 1000"
             )

      refute has_element?(view, "#swarm-dispatcher_heartbeat_seconds[aria-invalid]")
      section_html(view)
    end

    test "the locked levers show their values and reasons, with no input", %{conn: conn} do
      stub_swarm(@active_manager)
      view = open(conn)

      assert has_element?(view, "#swarm-locked .hl-setting", "Auto-lock managers")
      assert has_element?(view, "#swarm-locked .hl-setting-help", "unrecoverable")
      assert has_element?(view, "#swarm-locked .hl-setting", "Raft election tick")
      refute has_element?(view, "#swarm-locked input")
      section_html(view)
    end

    test "a node outside a swarm says so and offers no levers", %{conn: conn} do
      stub_swarm(%{"LocalNodeState" => "inactive", "ControlAvailable" => false})
      view = open(conn)

      assert has_element?(view, "#infra-swarm #swarm-not-in-swarm.hl-notice.hl-warning")
      assert has_element?(view, "#swarm-not-in-swarm", "docker swarm init")
      refute has_element?(view, "#swarm-settings")
      refute has_element?(view, "#swarm-locked")
      section_html(view)
    end

    test "a worker node says so and offers no levers", %{conn: conn} do
      stub_swarm(%{"LocalNodeState" => "active", "ControlAvailable" => false})
      view = open(conn)

      assert has_element?(view, "#infra-swarm #swarm-not-a-manager.hl-notice.hl-warning")
      refute has_element?(view, "#swarm-settings")
      section_html(view)
    end

    test "an unreadable daemon is an error notice in the cluster group", %{conn: conn} do
      stub(Homelab.Mocks.Orchestrator, :driver_id, fn -> "docker_swarm" end)

      stub(Homelab.Mocks.DockerClient, :get, fn _, _ ->
        {:error, {:connection_error, :econnrefused}}
      end)

      view = open(conn)

      assert has_element?(view, "#infra-swarm #swarm-error.hl-notice.hl-error", "econnrefused")
      refute has_element?(view, "#swarm-settings")
      section_html(view)
    end
  end

  describe "orchestrator and reverse proxy" do
    test "are segmented choices with the selected one pressed", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      assert has_element?(
               view,
               "#orchestrator-choices[role='group'] #orchestrator-docker_engine.hl-primary[aria-pressed='true']" <>
                 "[phx-click='save_orchestrator'][phx-value-driver='docker_engine']"
             )

      assert has_element?(
               view,
               "#orchestrator-docker_swarm[aria-pressed='false'][phx-click='save_orchestrator'][phx-value-driver='docker_swarm']"
             )

      refute has_element?(view, "#orchestrator-docker_swarm.hl-primary")

      assert has_element?(
               view,
               "#gateway-choices #gateway-traefik.hl-primary[aria-pressed='true']" <>
                 "[phx-click='save_gateway'][phx-value-driver='traefik']"
             )

      assert has_element?(view, "#infra-orchestrator .hl-setting-help", "Docker Swarm:")
      section_html(view)
    end

    test "choosing an orchestrator saves at once and presses it", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      view |> element("#orchestrator-docker_swarm") |> render_click()

      assert Settings.get("orchestrator") == "docker_swarm"
      assert has_element?(view, "#orchestrator-docker_swarm[aria-pressed='true']")
      assert has_element?(view, "#orchestrator-docker_engine[aria-pressed='false']")
      refute has_element?(view, "#settings-savebar")
    end

    test "choosing a reverse proxy saves at once", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      view |> element("#gateway-traefik") |> render_click()

      assert Settings.get("gateway") == "traefik"
      assert has_element?(view, "#flash-info", "Gateway updated")
      refute has_element?(view, "#settings-savebar")
    end
  end

  describe "network addresses" do
    @range "#settings-form #infra-network-addresses #network-range"

    defp save_range(view, range) do
      view
      |> form("#settings-form", %{"network_addresses" => %{"range" => range}})
      |> render_submit()
    end

    test "the field shows the range in use, and says how an app gets on a new one",
         %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      assert has_element?(view, @range <> "[value='172.16.0.0/16']")
      assert has_element?(view, "#infra-network-addresses", "stop the app and start it again")
      assert has_element?(view, "#infra-network-addresses", "A space keeps the addresses it has")
    end

    test "each half says what it is for and has room for, as the range is typed",
         %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)
      assert has_element?(view, "#infra-network-range-apps", "172.16.0.0/17")
      assert has_element?(view, "#infra-network-range-apps", "512 apps")
      assert has_element?(view, "#infra-network-range-spaces", "172.16.128.0/17")
      assert has_element?(view, "#infra-network-range-spaces", "128 spaces")

      typed = fn range ->
        view
        |> form("#settings-form", %{"network_addresses" => %{"range" => range}})
        |> render_change()
      end

      typed.("10.60.0.0/20")
      assert has_element?(view, "#infra-network-range-apps", "10.60.0.0/21")
      assert has_element?(view, "#infra-network-range-apps", "32 apps")
      assert has_element?(view, "#infra-network-range-spaces", "8 spaces")

      typed.("10.60.0.0/21")
      assert has_element?(view, "#network-range-error", "too small")
      refute has_element?(view, "#infra-network-range-apps")
    end

    test "the half for apps is not one to trust while the network of a space is in it",
         %{conn: conn} do
      stub_engine(engine_info())
      assert conn |> open() |> has_element?("#infra-network-range-apps", "give it this range")

      old = %{
        "Name" => "homelab_tenant_old",
        "IPAM" => %{"Config" => [%{"Subnet" => "172.16.2.0/24"}]}
      }

      stub_engine(engine_info(), [old])
      view = open(conn)
      refute has_element?(view, "#infra-network-range-apps", "give it this range")
      assert has_element?(view, "#infra-network-range-apps", "homelab_tenant_old (172.16.2.0/24)")

      view
      |> form("#settings-form", %{"network_addresses" => %{"range" => "10.60.0.0/16"}})
      |> render_change()

      assert has_element?(view, "#infra-network-range-apps", "give it this range")
    end

    test "another range saves from the save bar", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      view
      |> form("#settings-form", %{"network_addresses" => %{"range" => "10.60.0.0/16"}})
      |> render_change()

      assert has_element?(view, "#settings-savebar", "Network addresses")
      view |> form("#settings-form") |> render_submit()

      assert Settings.get("network_range") == "10.60.0.0/16"
      assert has_element?(view, @range <> "[value='10.60.0.0/16']")
      refute has_element?(view, "#settings-savebar")
    end

    test "one that is none, or that this host uses, is refused and stays unsaved",
         %{conn: conn} do
      stub_engine(engine_info())
      HostRoutesStub.stage("10.60.0.0/24 dev wg0 scope link")
      view = open(conn)

      save_range(view, "10.60.0.0")
      assert has_element?(view, "#flash-error", "no range of IPv4 addresses")

      save_range(view, "10.60.0.0/16")
      assert has_element?(view, "#flash-error", "10.60.0.0/24 dev wg0")
      assert has_element?(view, @range <> "[value='10.60.0.0/16']")
      assert has_element?(view, "#settings-savebar", "Network addresses")
      assert Settings.get("network_range") == nil
    end

    test "say why the range of .env is refused, until another one is saved", %{conn: conn} do
      stub_engine(engine_info())
      System.put_env("HOMELAB_NETWORK_RANGE", "10.60.0.0")
      on_exit(fn -> System.delete_env("HOMELAB_NETWORK_RANGE") end)
      ExUnit.CaptureLog.capture_log(&Network.settle_range/0)
      view = open(conn)

      assert has_element?(view, @range <> "[value='10.60.0.0']")
      assert has_element?(view, "#network-range-refused[role=alert]", "HOMELAB_NETWORK_RANGE")
      assert has_element?(view, "#network-range-refused", "no range of IPv4 addresses")
      refute has_element?(view, "#network-range-error")

      save_range(view, "10.70.0.0/16")
      assert has_element?(view, @range <> "[value='10.70.0.0/16']")
      refute has_element?(view, "#network-range-refused")
    end

    test "is not there on Docker Swarm, where Docker chooses them", %{conn: conn} do
      stub_swarm(@active_manager)
      refute conn |> open() |> has_element?("#infra-network-addresses")
    end
  end

  describe "storage roots" do
    test "are fields of the settings form", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      assert has_element?(
               view,
               "#settings-form #storage-roots #storage-adoption-root.hl-input[name='storage[adoption_root]']"
             )

      assert has_element?(
               view,
               "#settings-form #storage-roots #storage-managed-root.hl-input[name='storage[managed_root]']"
             )

      section_html(view)
    end

    test "an absolute path saves from the save bar", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      view
      |> form("#settings-form", %{"storage" => %{"managed_root" => "/srv/homelab/managed"}})
      |> render_change()

      assert has_element?(view, "#settings-savebar", "Managed root")

      view |> form("#settings-form") |> render_submit()

      assert Settings.get("managed_root") == "/srv/homelab/managed"
      refute has_element?(view, "#settings-savebar")
    end

    test "a relative path is refused and stays unsaved", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      view
      |> form("#settings-form", %{"storage" => %{"adoption_root" => "~/homelab"}})
      |> render_submit()

      assert has_element?(view, "#flash-error", "must be an absolute host path")
      assert Settings.get("adoption_root") == nil
      assert has_element?(view, "#storage-adoption-root[value='~/homelab']")
      assert has_element?(view, "#settings-savebar", "Adoption root")
    end
  end

  describe "Danger" do
    test "the orphan sweep is a segmented choice outside the settings form", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      assert has_element?(
               view,
               "#infra-danger #sweep-mode-choices[role='group'] " <>
                 "#sweep-mode-sever_only.hl-primary[aria-pressed='true']" <>
                 "[phx-click='save_sweep_mode'][phx-value-mode='sever_only']"
             )

      assert has_element?(
               view,
               "#sweep-mode-armed[aria-pressed='false'][phx-value-mode='armed'][data-confirm]"
             )

      assert has_element?(
               view,
               "#sweep-mode-paused[aria-pressed='false'][phx-value-mode='paused']"
             )

      refute has_element?(view, "#settings-form #infra-danger")
      refute has_element?(view, "#orphans")
      section_html(view)
    end

    test "choosing a sweep mode saves at once and presses it", %{conn: conn} do
      stub_engine(engine_info())
      view = open(conn)

      view |> element("#sweep-mode-armed") |> render_click()

      assert Settings.get("reconciler_sweep_mode") == "armed"
      assert has_element?(view, "#sweep-mode-armed.hl-primary[aria-pressed='true']")
      assert has_element?(view, "#sweep-mode-sever_only[aria-pressed='false']")
      refute has_element?(view, "#settings-savebar")
    end

    test "tracked orphans are a table in the Danger group, each with Remove now",
         %{conn: conn} do
      stub_engine(engine_info())
      test_pid = self()

      orphan = %{
        id: "0123456789abcdef",
        name: "plex-preview",
        state: :running,
        health: :none,
        replicas: 1,
        image: "linuxserver/plex:latest",
        labels: %{
          "homelab.managed" => "true",
          "homelab.tenant" => "media",
          "homelab.app" => "plex"
        }
      }

      Homelab.Mocks.Orchestrator
      |> stub(:list_services, fn -> {:ok, [orphan]} end)
      |> stub(:publish, fn _id, _network -> :ok end)
      |> stub(:unpublish, fn _id, _network -> :ok end)
      |> stub(:undeploy, fn id ->
        send(test_pid, {:undeployed, id})
        :ok
      end)

      start_supervised!({Reconciler, interval: :manual})
      :ok = Reconciler.sync_now()

      view = open(conn)

      row = "#infra-danger .hl-table-well #orphans #orphan-0123456789abcdef"
      assert has_element?(view, row, "plex-preview")
      assert has_element?(view, row, "0123456789ab")
      refute has_element?(view, row, "0123456789abcdef")
      assert has_element?(view, row, "media / plex")

      assert has_element?(
               view,
               "#{row} #remove-orphan-0123456789abcdef.hl-btn-danger[data-confirm]" <>
                 "[phx-click='remove_orphan'][phx-value-id='0123456789abcdef']"
             )

      section_html(view)

      view |> element("#remove-orphan-0123456789abcdef") |> render_click()

      assert_receive {:undeployed, "0123456789abcdef"}, 2_000
      refute has_element?(view, "#orphans")
    end
  end
end
