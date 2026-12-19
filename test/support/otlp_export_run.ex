defmodule Homelab.Test.OtlpExportRun do
  @moduledoc """
  Starts HIAB's OTLP export in this node and sends one of each signal through it. Run it
  in a `Homelab.Test.OtelPeer`.
  """

  require Logger
  require OpenTelemetry.Tracer, as: Tracer

  alias Homelab.Observability
  alias Homelab.Observability.MetricsBridge

  @doc """
  Exports, under `config`, a span and an error log written inside it, both named
  `message`, and one failed backup run. Returns the span's trace id in hex.

  Traces and metrics have been exported when this returns. The log handler exports on
  its own timer, within 5 seconds.
  """
  def run(config, message) do
    :ok = Observability.start(config)

    {:ok, _bridge} =
      GenServer.start(MetricsBridge, [metrics: HomelabWeb.Telemetry.otlp_metrics()],
        name: MetricsBridge
      )

    trace_id =
      Tracer.with_span message do
        Logger.error(message)
        Tracer.current_span_ctx() |> :otel_span.trace_id() |> Integer.to_string(16)
      end

    :telemetry.execute([:homelab, :backup, :finished], %{count: 1}, %{
      status: :failed,
      backup_job_id: 1,
      deployment_id: 1
    })

    :ok = :otel_tracer_provider.force_flush()
    :ok = :otel_meter_provider.force_flush()

    trace_id |> String.downcase() |> String.pad_leading(32, "0")
  end
end
