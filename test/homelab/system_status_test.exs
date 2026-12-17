defmodule Homelab.SystemStatusTest do
  # Not async: the monitor is a named process with a named table, and the checks read
  # process names (`GenServer.whereis/1`) that the tests register.
  use Homelab.DataCase, async: false

  import Mox

  alias Homelab.Services.SystemStatusMonitor
  alias Homelab.SystemStatus

  setup :verify_on_exit!

  @services [
    {Homelab.Services.DockerEventListener, "Docker event listener"},
    {Homelab.Services.BackupScheduler, "Backup scheduler"},
    {Homelab.Services.CertManager, "Certificate manager"}
  ]

  defp status(overrides) do
    struct!(
      %SystemStatus{
        database: :ok,
        docker: :ok,
        services: for({module, label} <- @services, do: {module, label, :running})
      },
      overrides
    )
  end

  defp stopped(module) do
    for {m, label} <- @services, do: {m, label, if(m == module, do: :not_running, else: :running)}
  end

  describe "problems/1" do
    test "nothing wrong is ready" do
      assert SystemStatus.problems(status([])) == []
      assert SystemStatus.ready?(status([]))
    end

    test "a database that does not answer" do
      s = status(database: :unavailable)
      assert SystemStatus.problems(s) == ["Database unavailable"]
      refute SystemStatus.ready?(s)
    end

    test "a Docker daemon that does not answer" do
      s = status(docker: :unreachable)
      assert SystemStatus.problems(s) == ["Docker unreachable"]
      refute SystemStatus.ready?(s)
    end

    test "each background service that is not running is named" do
      for {module, label} <- @services do
        s = status(services: stopped(module))
        assert SystemStatus.problems(s) == ["#{label} not running"]
        refute SystemStatus.ready?(s)
      end
    end

    test "every failure at once, one line each" do
      s =
        status(
          database: :unavailable,
          docker: :unreachable,
          services: for({m, l} <- @services, do: {m, l, :not_running})
        )

      assert SystemStatus.problems(s) == [
               "Database unavailable",
               "Docker unreachable",
               "Docker event listener not running",
               "Backup scheduler not running",
               "Certificate manager not running"
             ]
    end
  end

  describe "the checks" do
    test "the database check asks the database" do
      assert SystemStatus.database() == :ok
    end

    test "the Docker check pings the daemon, with a short timeout" do
      Process.put(:docker_client, Homelab.Mocks.DockerClient)

      expect(Homelab.Mocks.DockerClient, :get, fn "/_ping", opts ->
        assert opts[:receive_timeout] == 2_000
        {:ok, "OK"}
      end)

      assert SystemStatus.docker() == :ok
    end

    test "a daemon that does not answer is unreachable" do
      Process.put(:docker_client, Homelab.Mocks.DockerClient)

      expect(Homelab.Mocks.DockerClient, :get, fn "/_ping", _ ->
        {:error, {:connection_error, :econnrefused}}
      end)

      assert SystemStatus.docker() == :unreachable
    end

    test "a service is running when its process is registered" do
      Process.register(self(), Homelab.Services.CertManager)

      assert {Homelab.Services.CertManager, "Certificate manager", :running} in SystemStatus.services()

      assert {Homelab.Services.BackupScheduler, "Backup scheduler", :not_running} in SystemStatus.services()
    end
  end

  describe "the monitor" do
    test "there is no status without it" do
      assert SystemStatus.current() == :monitor_not_running
    end

    test "checks on start, keeps the result and broadcasts it" do
      Phoenix.PubSub.subscribe(Homelab.PubSub, SystemStatus.topic())

      pid = start_supervised!({SystemStatusMonitor, interval: :manual})

      assert_receive {:system_status, %SystemStatus{} = first}
      # The test config's Docker client is a daemon that cannot be reached, and tests
      # start no background services.
      assert first.database == :ok
      assert first.docker == :unreachable
      assert Enum.all?(first.services, &match?({_, _, :not_running}, &1))

      _ = :sys.get_state(pid)
      assert SystemStatus.current() == first
    end

    test "a new check replaces the kept result" do
      Phoenix.PubSub.subscribe(Homelab.PubSub, SystemStatus.topic())
      start_supervised!({SystemStatusMonitor, interval: :manual})
      assert_receive {:system_status, _}

      Process.register(self(), Homelab.Services.CertManager)
      latest = SystemStatusMonitor.check_now()

      assert_receive {:system_status, ^latest}
      assert {Homelab.Services.CertManager, "Certificate manager", :running} in latest.services
      assert SystemStatus.current() == latest
    end

    test "rechecks on its interval" do
      Phoenix.PubSub.subscribe(Homelab.PubSub, SystemStatus.topic())
      start_supervised!({SystemStatusMonitor, interval: 10})

      assert_receive {:system_status, _}
      assert_receive {:system_status, _}
      assert_receive {:system_status, _}
    end

    test "its status goes with it" do
      pid = start_supervised!({SystemStatusMonitor, interval: :manual})
      _ = :sys.get_state(pid)
      assert %SystemStatus{} = SystemStatus.current()

      ref = Process.monitor(pid)
      stop_supervised!(SystemStatusMonitor)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}

      assert SystemStatus.current() == :monitor_not_running
    end
  end
end
