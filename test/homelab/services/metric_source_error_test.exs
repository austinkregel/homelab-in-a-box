defmodule Homelab.Services.MetricSourceErrorTest do
  @moduledoc """
  The metrics sources say why they failed: the collector when it cannot answer, its
  snapshot when Traefik could not be scraped, and Docker disk usage when the daemon
  could not report it.
  """
  # DataCase, not ExUnit.Case: a poll persists from the collector's own process, so it
  # needs the sandbox in shared mode.
  use Homelab.DataCase, async: false

  alias Homelab.Services.MetricsCollector
  alias Homelab.System.DockerDisk
  alias Homelab.System.TraefikMetrics

  describe "MetricsCollector.fetch_latest/0" do
    test "is nil before the first poll" do
      start_supervised!({MetricsCollector, []})
      assert MetricsCollector.fetch_latest() == {:ok, nil}
    end

    test "says the collector is not running" do
      assert MetricsCollector.fetch_latest() == {:error, :noproc}

      assert MetricsCollector.error_message(:noproc) ==
               "The metrics collector is not running."
    end

    test "says why the collector stopped while answering" do
      test = self()

      pid =
        spawn(fn ->
          Process.register(self(), MetricsCollector)
          send(test, :registered)

          receive do
            {:"$gen_call", _from, :get_latest} -> exit(:collector_wedged)
          end
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
      assert_receive :registered

      assert {:error, :collector_wedged} = MetricsCollector.fetch_latest()

      assert MetricsCollector.error_message(:collector_wedged) ==
               "The metrics collector stopped while answering: :collector_wedged"
    end

    test "says the collector did not answer in time" do
      assert MetricsCollector.error_message(:timeout) ==
               "The metrics collector did not answer within 5 seconds."
    end
  end

  describe "a poll whose Traefik scrape fails" do
    setup do
      bypass = Bypass.open()
      previous = Application.get_env(:homelab, TraefikMetrics)

      Application.put_env(:homelab, TraefikMetrics,
        metrics_url: "http://localhost:#{bypass.port}/metrics"
      )

      on_exit(fn ->
        if previous,
          do: Application.put_env(:homelab, TraefikMetrics, previous),
          else: Application.delete_env(:homelab, TraefikMetrics)
      end)

      Bypass.stub(bypass, "GET", "/metrics", &Plug.Conn.resp(&1, 502, ""))
      :ok
    end

    test "carries the reason instead of an empty scrape" do
      Phoenix.PubSub.subscribe(Homelab.PubSub, "metrics:update")
      pid = start_supervised!({MetricsCollector, []})

      send(pid, :poll)

      # The poll shells out for host metrics before it scrapes Traefik.
      assert_receive {:metrics, metrics}, 15_000

      assert metrics.traefik_error == {:http_error, 502}
      refute Map.has_key?(metrics, :traefik)
      assert MetricsCollector.fetch_latest() == {:ok, metrics}
    end
  end

  describe "TraefikMetrics.error_message/1" do
    setup do
      previous = Application.get_env(:homelab, TraefikMetrics)

      Application.put_env(:homelab, TraefikMetrics,
        metrics_url: "http://traefik.test:8080/metrics"
      )

      on_exit(fn ->
        if previous,
          do: Application.put_env(:homelab, TraefikMetrics, previous),
          else: Application.delete_env(:homelab, TraefikMetrics)
      end)
    end

    test "names the endpoint and what went wrong" do
      assert TraefikMetrics.error_message({:http_error, 404}) ==
               "Traefik answered HTTP 404 at http://traefik.test:8080/metrics."

      assert TraefikMetrics.error_message(
               {:connection_error, %Req.TransportError{reason: :nxdomain}}
             ) ==
               "Could not connect to Traefik at http://traefik.test:8080/metrics: " <>
                 "non-existing domain."
    end
  end

  describe "DockerDisk.error_message/1" do
    test "says what the daemon did" do
      assert DockerDisk.error_message({:connection_error, %Req.TransportError{reason: :enoent}}) =~
               "Could not connect to the Docker daemon: "

      assert DockerDisk.error_message({:http_error, 500, %{"message" => "boom"}}) ==
               "Docker answered HTTP 500: boom"

      assert DockerDisk.error_message({:http_error, 502, "bad gateway"}) ==
               "Docker answered HTTP 502: bad gateway"

      assert DockerDisk.error_message({:not_found, %{"message" => "page not found"}}) ==
               "Docker answered HTTP 404: page not found"

      assert DockerDisk.error_message({:unexpected_body, "<html>"}) ==
               "Docker answered with \"<html>\" instead of a disk usage report."

      assert DockerDisk.error_message(
               {:api_version_unavailable, "Docker answered GET /version with HTTP 403"}
             ) == "Docker answered GET /version with HTTP 403"
    end
  end
end
