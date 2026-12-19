defmodule HomelabWeb.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  alias Homelab.Observability
  alias Homelab.Observability.MetricsBridge

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children = [
      # Telemetry poller will execute the given period measurements
      # every 10_000ms. Learn more here: https://hexdocs.pm/telemetry_metrics
      {:telemetry_poller, measurements: periodic_measurements(), period: 10_000}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc """
  Starts what records `otlp_metrics/0` as OpenTelemetry instruments, or returns `:ignore`
  when metrics are not exported over OTLP (see `Homelab.Observability`).
  """
  def start_otlp_bridge do
    if Observability.current().metrics do
      MetricsBridge.start_link(metrics: otlp_metrics(), observe: otlp_observations())
    else
      :ignore
    end
  end

  def metrics do
    [
      # Phoenix Metrics
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      summary("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      summary("homelab.repo.query.total_time",
        unit: {:native, :millisecond},
        description: "The sum of the other measurements"
      ),
      summary("homelab.repo.query.decode_time",
        unit: {:native, :millisecond},
        description: "The time spent decoding the data received from the database"
      ),
      summary("homelab.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "The time spent executing the query"
      ),
      summary("homelab.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "The time spent waiting for a database connection"
      ),
      summary("homelab.repo.query.idle_time",
        unit: {:native, :millisecond},
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),

      # VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io")
    ]
  end

  @doc """
  The metrics exported over OTLP. A curated subset of `metrics/0` with histograms in
  place of summaries, plus HIAB's own outcomes, which `priv/vmalert` alerts
  on. Each name becomes an instrument, so each must be unique across this list.
  """
  def otlp_metrics do
    duration_buckets = [10, 50, 100, 250, 500, 1_000, 2_500, 5_000]

    [
      counter("homelab.release.finished",
        event_name: [:homelab, :release, :finished],
        tags: [:status],
        description: "Releases that reached a final status, by that status"
      ),
      counter("homelab.backup.finished",
        event_name: [:homelab, :backup, :finished],
        tags: [:status],
        description: "Backup runs that completed or failed, by outcome"
      ),
      distribution("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: duration_buckets]
      ),
      distribution("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond},
        reporter_options: [buckets: duration_buckets]
      ),
      distribution("homelab.repo.query.total_time",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [5, 10, 25, 50, 100, 250, 500, 1_000]]
      ),
      last_value("vm.memory.total", unit: {:byte, :byte}),
      last_value("vm.total_run_queue_lengths.total")
    ]
  end

  @doc "Gauges read on each export rather than recorded from events."
  def otlp_observations do
    [
      {:"homelab.deployments", %{unit: :"1", description: "Deployments in each status"},
       {Homelab.Observability.Metrics, :deployments_by_status, []}}
    ]
  end

  defp periodic_measurements do
    [
      # A module, function and arguments to be invoked periodically.
      # This function must call :telemetry.execute/3 and a metric must be added above.
      # {HomelabWeb, :count_users, []}
    ]
  end
end
