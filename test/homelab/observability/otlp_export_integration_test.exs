defmodule Homelab.Observability.OtlpExportIntegrationTest do
  @moduledoc """
  HIAB's traces, metrics and logs reach real VictoriaTraces, VictoriaMetrics and
  VictoriaLogs (`:integration`; see `Homelab.SwarmTestDaemon`), read back through their
  query APIs.

  The three run on the test daemon with a published port each, and are reached at the
  daemon's own address, which a Swarm manager reports as its `NodeAddr`. The export runs
  in a peer node (`Homelab.Test.OtelPeer`) under a service name of its own.
  """
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 180_000

  alias Homelab.Docker.Client
  alias Homelab.Observability.Exporter
  alias Homelab.SwarmTestDaemon
  alias Homelab.Test.{OtelPeer, OtlpExportRun}

  setup do
    SwarmTestDaemon.use!()

    assert {:ok, %{"Swarm" => %{"NodeAddr" => address}}} = Client.get("/info")

    # VictoriaTraces hides a trace from queries for its first 30 seconds unless told
    # otherwise.
    vt_args = ["-search.latencyOffset=0s", "-insert.indexFlushInterval=1s"]

    %{
      vm: start!("victoriametrics/victoria-metrics:v1.151.0", 8428, address),
      vl: start!("victoriametrics/victoria-logs:v1.52.0", 9428, address),
      vt: start!("victoriametrics/victoria-traces:v0.11.1", 10_428, address, vt_args)
    }
  end

  test "a span, a metric and an error log sent by HIAB can be queried back", %{
    vm: vm,
    vl: vl,
    vt: vt
  } do
    id = System.unique_integer([:positive])
    service = "hiab-it-#{id}"
    message = "hiab export integration #{id}"

    config = %{
      traces: vt <> "/insert/opentelemetry/v1/traces",
      metrics: vm <> "/opentelemetry/v1/metrics",
      logs: vl <> "/insert/opentelemetry/v1/logs"
    }

    peer = OtelPeer.start!(%{"OTEL_SERVICE_NAME" => service})
    trace_id = OtelPeer.call(peer, OtlpExportRun, :run, [config, message])

    assert [series] =
             await_lines(vm <> "/api/v1/export",
               "match[]": ~s({__name__="homelab.backup.finished","service.name"="#{service}"})
             )

    assert %{"metric" => %{"status" => "failed"}, "values" => [1 | _]} = series

    assert [log] =
             await_lines(vl <> "/select/logsql/query",
               query: ~s(_time:1h "service.name":="#{service}" severity_number:>=17)
             )

    assert log["_msg"] =~ message
    assert log["severity_number"] == "17"
    assert log["trace_id"] == trace_id

    traces =
      await(vt <> "/select/jaeger/api/traces", [service: service, lookback: "1h"], fn body ->
        match?(%{"data" => [_ | _]}, Jason.decode!(body))
      end)

    assert %{"data" => [%{"traceID" => ^trace_id, "spans" => [%{"operationName" => ^message}]}]} =
             Jason.decode!(traces)

    for {signal, url} <- [traces: config.traces, metrics: config.metrics, logs: config.logs] do
      assert OtelPeer.call(peer, Exporter, :status, [signal, url]) == :ok
    end
  end

  # Creates a container of `image` run with `args`, publishing `port` on a port the daemon
  # picks, starts it, and returns its base URL once it answers.
  defp start!(image, port, address, args \\ []) do
    SwarmTestDaemon.pull!(image)

    container =
      SwarmTestDaemon.create_container!(
        "hiab-otlp-#{port}-#{System.unique_integer([:positive])}",
        %{
          "Image" => image,
          "Cmd" => args,
          "ExposedPorts" => %{"#{port}/tcp" => %{}},
          "HostConfig" => %{"PortBindings" => %{"#{port}/tcp" => [%{"HostPort" => ""}]}}
        }
      )

    assert {:ok, _} = Client.post("/containers/#{container}/start")

    assert {:ok, %{"NetworkSettings" => %{"Ports" => ports}}} =
             Client.get("/containers/#{container}/json")

    [%{"HostPort" => host_port} | _] = Map.fetch!(ports, "#{port}/tcp")
    url = "http://#{address}:#{host_port}"

    assert %Req.Response{status: 200} = Req.get!(url <> "/health", poll(fn _body -> true end))
    url
  end

  defp await_lines(url, params) do
    url
    |> await(params, &(&1 != ""))
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # The raw body of the first 200 response `done?` accepts. What was sent becomes searchable
  # within a few seconds of arriving, and the log handler sends within 5 seconds.
  defp await(url, params, done?) do
    assert %Req.Response{status: 200, body: body} =
             Req.get!(url, [params: params] ++ poll(done?))

    assert done?.(body), "#{url} never returned the exported data; last body: #{inspect(body)}"
    body
  end

  defp poll(done?) do
    [
      decode_body: false,
      retry: fn
        _request, %Req.Response{status: 200, body: body} -> not done?.(body)
        _request, _other -> true
      end,
      retry_delay: 500,
      max_retries: 60,
      retry_log_level: false
    ]
  end
end
