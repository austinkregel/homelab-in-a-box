defmodule Homelab.Telemetry do
  @moduledoc """
  Time-series telemetry: persists periodic metric snapshots into `metric_samples`
  and serves them back as series for charting.

  `Homelab.Services.MetricsCollector` calls `record_snapshot/2` on every poll and
  `prune/1` on a slow schedule. The Dashboard reads raw series via `series/1` and
  `host_series/2`; the Telemetry page and a deployment's Traffic tab, whose windows run
  to 24 hours, read them cut into time buckets via `bucketed_series/1` and
  `bucketed_delta_series/1`.

  Not to be confused with `HomelabWeb.Telemetry`, which wires up the framework's
  `:telemetry` metrics for LiveDashboard and the OTLP export.
  """

  import Ecto.Query

  alias Homelab.Repo
  alias Homelab.Telemetry.Sample

  @default_retention_days 7
  @default_window_minutes 30

  # The index of the `width`-second bucket, counted from the Unix epoch, that a sample
  # recorded at `recorded_at` falls in.
  defmacrop bucket(recorded_at, width) do
    quote do
      fragment(
        "floor(extract(epoch from ?) / ?)::bigint",
        unquote(recorded_at),
        type(unquote(width), :integer)
      )
    end
  end

  # --- Writing --------------------------------------------------------------

  @doc """
  Flattens a `MetricsCollector` snapshot into rows and bulk-inserts them.

  `combined` is the map broadcast on `"metrics:update"` (host metrics plus a
  `:traefik` sub-map and a `:docker` info map). Returns `{count, nil}` from
  `insert_all`, or `{0, nil}` when the snapshot yields no numeric samples.
  """
  def record_snapshot(combined, now \\ DateTime.utc_now()) when is_map(combined) do
    now = DateTime.truncate(now, :microsecond)

    case rows_from_snapshot(combined, now) do
      [] -> {0, nil}
      rows -> Repo.insert_all(Sample, rows)
    end
  end

  @doc """
  Pure transform: turns a snapshot map into a list of insertable sample rows.

  Only numeric values are emitted; missing or non-numeric fields are skipped so a
  partial snapshot (e.g. Docker unreachable) still records whatever it has.
  """
  def rows_from_snapshot(combined, %DateTime{} = now) when is_map(combined) do
    []
    |> host_rows(combined, now)
    |> disk_rows(combined, now)
    |> docker_rows(combined, now)
    |> traefik_rows(combined, now)
  end

  defp host_rows(rows, combined, now) do
    rows
    |> put_row(now, "host", nil, "cpu_percent", combined[:cpu_percent])
    |> put_row(now, "host", nil, "memory_percent", combined[:memory_percent])
    |> put_row(now, "host", nil, "memory_used", combined[:memory_used])
    |> put_row(now, "host", nil, "memory_total", combined[:memory_total])
  end

  defp disk_rows(rows, combined, now) do
    combined
    |> Map.get(:disk, [])
    |> List.wrap()
    |> Enum.reduce(rows, fn
      %{mount: mount} = d, acc ->
        acc
        |> put_row(now, "host", "disk:" <> to_string(mount), "disk_percent", d[:percent])
        |> put_row(now, "host", "disk:" <> to_string(mount), "disk_used", d[:used])

      _, acc ->
        acc
    end)
  end

  defp docker_rows(rows, combined, now) do
    docker = Map.get(combined, :docker, %{})

    rows
    |> put_row(now, "docker", nil, "containers_total", docker["Containers"])
    |> put_row(now, "docker", nil, "containers_running", docker["ContainersRunning"])
    |> put_row(now, "docker", nil, "containers_stopped", docker["ContainersStopped"])
    |> put_row(now, "docker", nil, "images", docker["Images"])
  end

  defp traefik_rows(rows, combined, now) do
    combined
    |> Map.get(:traefik, %{})
    |> Enum.reduce(rows, fn
      {service, stats}, acc when is_map(stats) ->
        acc
        |> put_row(now, "traefik", to_string(service), "requests_total", stats[:requests_total])
        |> put_row(now, "traefik", to_string(service), "error_count", stats[:error_count])
        |> put_row(
          now,
          "traefik",
          to_string(service),
          "requests_bytes_total",
          stats[:requests_bytes_total]
        )
        |> put_row(
          now,
          "traefik",
          to_string(service),
          "responses_bytes_total",
          stats[:responses_bytes_total]
        )
        # Latency is a sum and a count rather than an average, because an average
        # of averages is not an average. Diffing both across a window and dividing
        # gives the mean latency OF THAT WINDOW; diffing a stored mean gives noise.
        |> put_row(
          now,
          "traefik",
          to_string(service),
          "duration_seconds_sum",
          stats[:duration_seconds_sum]
        )
        |> put_row(now, "traefik", to_string(service), "duration_count", stats[:duration_count])

      _, acc ->
        acc
    end)
  end

  # Appends a row only when the value is numeric; keeps insert_all rows uniform.
  defp put_row(rows, now, source, subject, metric, value) when is_number(value) do
    [
      %{recorded_at: now, source: source, subject: subject, metric: metric, value: value / 1}
      | rows
    ]
  end

  defp put_row(rows, _now, _source, _subject, _metric, _value), do: rows

  # --- Reading --------------------------------------------------------------

  @doc """
  Returns a single metric series as `[%{recorded_at: DateTime, value: float}]`
  ordered oldest-first.

  Options:
    * `:source`  — required, e.g. `"host"`
    * `:metric`  — required, e.g. `"cpu_percent"`
    * `:subject` — dimension; omit or pass `nil` for host-wide series
    * `:minutes` — look-back window (default #{@default_window_minutes})
    * `:since`   — explicit `%DateTime{}` lower bound (overrides `:minutes`)
    * `:limit`   — cap on returned points (most recent kept)
  """
  def series(opts) do
    source = Keyword.fetch!(opts, :source)
    metric = Keyword.fetch!(opts, :metric)
    subject = Keyword.get(opts, :subject)
    since = since_bound(opts)

    query =
      from s in Sample,
        where: s.source == ^source and s.metric == ^metric and s.recorded_at >= ^since,
        select: %{recorded_at: s.recorded_at, value: s.value},
        order_by: [asc: s.recorded_at]

    query = subject_where(query, subject)

    query =
      case Keyword.get(opts, :limit) do
        nil -> query
        limit when is_integer(limit) -> limit_recent(query, limit)
      end

    Repo.all(query)
  end

  @doc """
  A counter series turned into per-interval increments: what actually happened
  during the window, rather than the running total since the process started.

  Takes the same options as `series/1`. Each point carries the increment since
  the previous sample and how many seconds apart the two were, so a caller can
  render either a count or a rate. The first sample is dropped — it has no
  predecessor to diff against.
  """
  def delta_series(opts) do
    opts |> series() |> deltas()
  end

  @doc """
  Pure counterpart of `delta_series/1`: diffs an already-loaded series.

  A Traefik restart resets every counter to zero, which would otherwise show up
  as one enormous negative spike. A decrease means the counter restarted, and
  the requests served before the restart are simply not recoverable, so the
  interval is recorded as zero rather than guessed at.
  """
  def deltas(series) do
    series
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(fn [previous, current] ->
      %{
        recorded_at: current.recorded_at,
        value: max((current.value || 0) - (previous.value || 0), 0),
        seconds: DateTime.diff(current.recorded_at, previous.recorded_at)
      }
    end)
  end

  @doc """
  A metric series over the whole window, cut into at most about `:points` time buckets
  so a long window can be drawn without dropping any of it.

  Takes the options of `series/1` except `:limit`, plus `:points` (required). Buckets
  are `ceil(window / points)` seconds wide and aligned to the Unix epoch, so a bucket
  holds the same samples from one reload to the next. Only buckets holding a sample
  are returned, oldest first, each as:

    * `:value` — the AVERAGE of the bucket's samples
    * `:min`, `:max` — the smallest and largest sample in it
    * `:last` — its newest sample's value
    * `:recorded_at`, `:first_at` — its newest and oldest sample's time
    * `:samples` — how many samples it holds

  A window shorter than `points` samples comes back one sample per bucket, unchanged.
  """
  def bucketed_series(opts) do
    {since, width} = bucket_bounds(opts)

    query =
      from s in Sample,
        where:
          s.source == ^Keyword.fetch!(opts, :source) and
            s.metric == ^Keyword.fetch!(opts, :metric) and s.recorded_at >= ^since,
        group_by: selected_as(:bucket),
        order_by: selected_as(:bucket),
        select: %{
          bucket: selected_as(bucket(s.recorded_at, ^width), :bucket),
          recorded_at: max(s.recorded_at),
          first_at: min(s.recorded_at),
          value: avg(s.value),
          min: min(s.value),
          max: max(s.value),
          last: fragment("(array_agg(? ORDER BY ? DESC))[1]", s.value, s.recorded_at),
          samples: count()
        }

    query
    |> subject_where(Keyword.get(opts, :subject))
    |> Repo.all()
  end

  @doc """
  `delta_series/1` over the whole window, cut into the time buckets of
  `bucketed_series/1`: each point is the SUM of the increments that ended in its bucket,
  with `:seconds` the sum of their intervals, so `value / seconds` is the bucket's
  average rate. Points also carry `:bucket`, the bucket's index, for lining up the
  buckets of several series, and `:samples`, the number of increments summed.

  A decrease counts as zero, as in `deltas/1`; the window's first sample is the baseline
  for the second and is not itself an increment.
  """
  def bucketed_delta_series(opts) do
    {since, width} = bucket_bounds(opts)

    pairs =
      from s in Sample,
        where:
          s.source == ^Keyword.fetch!(opts, :source) and
            s.metric == ^Keyword.fetch!(opts, :metric) and s.recorded_at >= ^since,
        windows: [previous: [order_by: s.recorded_at]],
        select: %{
          recorded_at: s.recorded_at,
          value: s.value,
          previous_value: over(lag(s.value), :previous),
          previous_at: over(lag(s.recorded_at), :previous)
        }

    pairs = subject_where(pairs, Keyword.get(opts, :subject))

    Repo.all(
      from p in subquery(pairs),
        where: not is_nil(p.previous_at),
        group_by: selected_as(:bucket),
        order_by: selected_as(:bucket),
        select: %{
          bucket: selected_as(bucket(p.recorded_at, ^width), :bucket),
          recorded_at: max(p.recorded_at),
          value: sum(fragment("greatest(? - ?, 0)", p.value, p.previous_value)),
          seconds:
            fragment("sum(extract(epoch from ? - ?))::float8", p.recorded_at, p.previous_at),
          samples: count()
        }
    )
  end

  @doc "Total increase across a delta series — what the window added up to."
  def delta_total(deltas) when is_list(deltas),
    do: Enum.reduce(deltas, 0, fn point, sum -> sum + (point.value || 0) end)

  @doc "Convenience for host-wide series (subject `nil`)."
  def host_series(metric, opts \\ []) do
    series(Keyword.merge([source: "host", metric: metric], opts))
  end

  @doc """
  Lists the distinct subjects recorded for a `source`/`metric` within the window
  — e.g. every Traefik service, or every disk mount, seen recently.
  """
  def subjects(source, metric, opts \\ []) do
    since = since_bound(opts)

    Repo.all(
      from s in Sample,
        where: s.source == ^source and s.metric == ^metric and s.recorded_at >= ^since,
        where: not is_nil(s.subject),
        distinct: true,
        select: s.subject,
        order_by: [asc: s.subject]
    )
  end

  # A subject filter that distinguishes "host-wide" (IS NULL) from a named subject.
  defp subject_where(query, nil), do: from(s in query, where: is_nil(s.subject))
  defp subject_where(query, subject), do: from(s in query, where: s.subject == ^subject)

  # Take the most recent `limit` points, then re-sort ascending for charting.
  defp limit_recent(query, limit) do
    recent = from(s in exclude(query, :order_by), order_by: [desc: s.recorded_at], limit: ^limit)
    from s in subquery(recent), order_by: [asc: s.recorded_at]
  end

  defp since_bound(opts, now \\ DateTime.utc_now()) do
    case Keyword.get(opts, :since) do
      %DateTime{} = since ->
        since

      _ ->
        minutes = Keyword.get(opts, :minutes, @default_window_minutes)
        DateTime.add(now, -minutes * 60, :second)
    end
  end

  # The window's lower bound and the whole seconds a bucket spans to cut it into at most
  # `points` buckets (one more when the window straddles a bucket edge).
  defp bucket_bounds(opts) do
    points = Keyword.fetch!(opts, :points)
    now = DateTime.utc_now()
    since = since_bound(opts, now)
    window = max(DateTime.diff(now, since), 1)
    {since, max(div(window + points - 1, points), 1)}
  end

  # --- Retention ------------------------------------------------------------

  @doc """
  Deletes samples older than the retention window. Returns `{deleted_count, nil}`.
  Pass `cutoff` to override; defaults to `now - retention_days`.
  """
  def prune(cutoff \\ nil) do
    cutoff = cutoff || DateTime.add(DateTime.utc_now(), -retention_days() * 86_400, :second)
    Repo.delete_all(from s in Sample, where: s.recorded_at < ^cutoff)
  end

  @doc "Configured retention window in days (`config :homelab, Homelab.Telemetry, retention_days:`)."
  def retention_days do
    Application.get_env(:homelab, __MODULE__, [])
    |> Keyword.get(:retention_days, @default_retention_days)
  end
end
