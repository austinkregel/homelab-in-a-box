defmodule Homelab.ObservabilityTest do
  use ExUnit.Case, async: false

  alias Homelab.Observability
  alias Homelab.Observability.Exporter
  alias Homelab.Test.{OtelPeer, OtlpExportRun}

  @off %{traces: nil, metrics: nil, logs: nil}

  describe "config_from_env/1" do
    test "nothing set exports nothing" do
      assert Observability.config_from_env(%{}) == @off
      refute Observability.enabled?(Observability.config_from_env(%{}))
    end

    test "an empty variable counts as unset" do
      env = %{"OTEL_EXPORTER_OTLP_ENDPOINT" => "", "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT" => ""}
      assert Observability.config_from_env(env) == @off
    end

    test "a per-signal endpoint is used exactly as given, and only for its signal" do
      url = "http://victoria-metrics:8428/opentelemetry/v1/metrics"

      assert Observability.config_from_env(%{"OTEL_EXPORTER_OTLP_METRICS_ENDPOINT" => url}) ==
               %{traces: nil, metrics: url, logs: nil}
    end

    test "the base endpoint gets each signal's path appended" do
      assert Observability.config_from_env(%{
               "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://collector:4318"
             }) ==
               %{
                 traces: "http://collector:4318/v1/traces",
                 metrics: "http://collector:4318/v1/metrics",
                 logs: "http://collector:4318/v1/logs"
               }

      assert %{traces: "https://otel.example/otlp/v1/traces"} =
               Observability.config_from_env(%{
                 "OTEL_EXPORTER_OTLP_ENDPOINT" => "https://otel.example/otlp/"
               })
    end

    test "a per-signal endpoint wins over the base for its signal" do
      env = %{
        "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://collector:4318",
        "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT" =>
          "http://victoria-logs:9428/insert/opentelemetry/v1/logs"
      }

      assert Observability.config_from_env(env) == %{
               traces: "http://collector:4318/v1/traces",
               metrics: "http://collector:4318/v1/metrics",
               logs: "http://victoria-logs:9428/insert/opentelemetry/v1/logs"
             }
    end

    test "a value that is not an http(s) URL with a host stops the boot" do
      for value <- ["victoria-metrics:8428", "grpc://collector:4317", "http://", "/v1/metrics"] do
        assert_raise ArgumentError, ~r/OTEL_EXPORTER_OTLP_METRICS_ENDPOINT is/, fn ->
          Observability.config_from_env(%{"OTEL_EXPORTER_OTLP_METRICS_ENDPOINT" => value})
        end
      end

      assert_raise ArgumentError, ~r/OTEL_EXPORTER_OTLP_ENDPOINT is/, fn ->
        Observability.config_from_env(%{"OTEL_EXPORTER_OTLP_ENDPOINT" => "collector"})
      end
    end
  end

  describe "start/1 with no endpoint" do
    setup do
      previous = Application.get_env(:homelab, Observability)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:homelab, Observability, previous),
          else: Application.delete_env(:homelab, Observability)
      end)
    end

    test "starts nothing and records that every signal is off" do
      assert Observability.start(@off) == :ok

      started = Enum.map(Application.started_applications(), &elem(&1, 0))
      refute :opentelemetry in started
      refute :opentelemetry_experimental in started
      refute :homelab_otlp_logs in :logger.get_handler_ids()
      assert Observability.current() == @off
    end
  end

  describe "start/1 with endpoints (in a peer node)" do
    @unreachable "http://127.0.0.1:9"

    defp started_apps(peer) do
      peer |> OtelPeer.call(Application, :started_applications, []) |> Enum.map(&elem(&1, 0))
    end

    defp handler_ids(peer), do: OtelPeer.call(peer, :logger, :get_handler_ids, [])

    defp phoenix_handlers(peer),
      do: OtelPeer.call(peer, :telemetry, :list_handlers, [[:phoenix, :router_dispatch, :start]])

    defp app_env(peer, app, key), do: OtelPeer.call(peer, Application, :get_env, [app, key])

    test "metrics only: a cumulative metric reader, no spans, no log handler" do
      peer = OtelPeer.start!()
      url = @unreachable <> "/opentelemetry/v1/metrics"

      assert OtelPeer.call(peer, Observability, :start, [%{@off | metrics: url}]) == :ok

      assert [%{module: :otel_metric_reader, config: config}] =
               app_env(peer, :opentelemetry_experimental, :readers)

      assert config.exporter == {Exporter, %{signal: :metrics, url: url}}
      assert config.default_temporality_mapping == Observability.cumulative_temporality()
      assert app_env(peer, :opentelemetry, :traces_exporter) == :none
      assert :opentelemetry_experimental in started_apps(peer)
      refute :homelab_otlp_logs in handler_ids(peer)
      assert phoenix_handlers(peer) == []
    end

    test "traces only: the span exporter and the instrumentation, nothing else" do
      peer = OtelPeer.start!()
      url = @unreachable <> "/insert/opentelemetry/v1/traces"

      assert OtelPeer.call(peer, Observability, :start, [%{@off | traces: url}]) == :ok

      assert app_env(peer, :opentelemetry, :traces_exporter) ==
               {Exporter, %{signal: :traces, url: url}}

      assert :opentelemetry in started_apps(peer)
      refute :opentelemetry_experimental in started_apps(peer)
      assert app_env(peer, :opentelemetry_experimental, :readers) == []
      refute :homelab_otlp_logs in handler_ids(peer)
      assert phoenix_handlers(peer) != []
    end

    test "logs only: a warning-level log handler with the metadata filter" do
      peer = OtelPeer.start!()
      url = @unreachable <> "/insert/opentelemetry/v1/logs"

      assert OtelPeer.call(peer, Observability, :start, [%{@off | logs: url}]) == :ok

      assert {:ok, handler} =
               OtelPeer.call(peer, :logger, :get_handler_config, [:homelab_otlp_logs])

      assert handler.level == :warning
      assert handler.exporter == {Exporter, %{signal: :logs, url: url}}
      assert Keyword.has_key?(handler.filters, :otlp_metadata)
      assert app_env(peer, :opentelemetry, :traces_exporter) == :none
      assert app_env(peer, :opentelemetry_experimental, :readers) == []
      assert phoenix_handlers(peer) == []
    end

    test "the base endpoint is used when the per-signal variables are set to nothing" do
      receiver = Bypass.open()
      test_pid = self()

      Bypass.stub(receiver, :any, :any, fn conn ->
        send(test_pid, {:received, conn.request_path})
        Plug.Conn.resp(conn, 200, "")
      end)

      # docker-compose.prod.yml passes each per-signal variable whether or not it is set
      # in .env, as an empty string when it is not.
      peer =
        OtelPeer.start!(%{
          "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://127.0.0.1:#{receiver.port}",
          "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => "",
          "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT" => "",
          "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT" => ""
        })

      config = OtelPeer.call(peer, Observability, :config_from_env, [])
      OtelPeer.call(peer, OtlpExportRun, :run, [config, "base endpoint"])

      assert_receive {:received, "/v1/traces"}, 10_000
      assert_receive {:received, "/v1/metrics"}, 10_000
      assert_receive {:received, "/v1/logs"}, 10_000
    end

    test "OTEL_SERVICE_NAME replaces the service name HIAB sets" do
      peer = OtelPeer.start!(%{"OTEL_SERVICE_NAME" => "hiab-staging"})

      assert OtelPeer.call(peer, Observability, :start, [%{@off | traces: @unreachable <> "/t"}]) ==
               :ok

      attributes =
        peer
        |> OtelPeer.call(:otel_tracer_provider, :resource, [])
        |> then(&OtelPeer.call(peer, :otel_resource, :attributes, [&1]))
        |> then(&OtelPeer.call(peer, :otel_attributes, :map, [&1]))

      assert attributes[:"service.name"] == "hiab-staging"
    end
  end
end
