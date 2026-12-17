defmodule HomelabWeb.TelemetryLive do
  @moduledoc """
  Dedicated telemetry dashboard: host CPU/memory/disk trends, Docker host state,
  and reverse-proxy traffic — all backed by the `metric_samples` time-series and
  a selectable look-back window.

  Series are seeded from persisted samples on mount and reloaded whenever a fresh
  snapshot is broadcast on `"metrics:update"` (the collector persists before it
  broadcasts, so the reload includes the newest point).
  """
  use HomelabWeb, :live_view

  alias Homelab.Services.MetricsCollector
  alias Homelab.Telemetry
  alias Homelab.Tenants
  alias Homelab.System.DockerDisk
  alias Homelab.System.TraefikMetrics

  # Look-back windows offered by the selector: {label, minutes}.
  @windows [{"30m", 30}, {"3h", 180}, {"24h", 1440}]

  # The most bars a chart draws. A window holding more samples than this is drawn as
  # time buckets, each the average of the samples in it (`Telemetry.bucketed_series/1`).
  @max_points 240

  # Plot geometry in viewBox units: a chart in a half-width card (CPU, Memory) and one in
  # a third-width card (a disk mount).
  @half %{width: 518, height: 122, left: 40, top: 8, bottom: 102}
  @third %{width: 320, height: 110, left: 36, top: 8, bottom: 90}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Homelab.PubSub, "metrics:update")
    end

    socket =
      socket
      |> assign(:page_title, "Telemetry")
      |> assign(:tenants, Tenants.list_active_tenants())
      |> assign(:windows, @windows)
      |> assign(:window_minutes, 30)
      |> assign(:retention_days, Telemetry.retention_days())
      |> assign_latest_metrics()
      |> load_docker_disk()
      |> load_series()

    {:ok, socket}
  end

  @impl true
  def handle_info({:metrics, metrics}, socket) do
    {:noreply, socket |> assign(metrics: metrics, collector_error: nil) |> load_series()}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event("set_window", %{"minutes" => minutes}, socket) do
    minutes = String.to_integer(minutes)
    {:noreply, socket |> assign(:window_minutes, minutes) |> load_series()}
  end

  def handle_event("refresh_docker_disk", _params, socket) do
    {:noreply, load_docker_disk(socket)}
  end

  @impl true
  def handle_async(:docker_disk, {:ok, result}, socket) do
    {:noreply, assign(socket, :docker_disk, result)}
  end

  def handle_async(:docker_disk, {:exit, reason}, socket) do
    {:noreply, assign(socket, :docker_disk, {:exit, reason})}
  end

  # --- Data loading ---------------------------------------------------------

  # `/system/df` can take up to 30 seconds on a large host, so it is read in a task and
  # the page keeps answering meanwhile. `docker_disk` is :loading until the read answers,
  # then `{:ok, summary}`, `{:error, reason}` when the daemon could not report it, or
  # `{:exit, reason}` when the read itself crashed.
  defp load_docker_disk(socket) do
    if connected?(socket) do
      socket
      |> assign(:docker_disk, :loading)
      |> start_async(:docker_disk, fn -> DockerDisk.collect() end)
    else
      assign(socket, :docker_disk, :loading)
    end
  end

  # `metrics` is nil both before the collector's first poll and when the collector
  # could not answer; `collector_error` says which.
  defp assign_latest_metrics(socket) do
    case MetricsCollector.fetch_latest() do
      {:ok, metrics} ->
        assign(socket, metrics: metrics, collector_error: nil)

      {:error, reason} ->
        assign(socket, metrics: nil, collector_error: MetricsCollector.error_message(reason))
    end
  end

  # Every chart reads the same table, so one failed read leaves no chart that can be
  # trusted: the page shows the database's error in their place, and the next snapshot
  # reads them all again.
  defp load_series(socket) do
    opts = [minutes: socket.assigns.window_minutes, points: @max_points]

    socket
    |> assign(:cpu_series, host_series("cpu_percent", opts))
    |> assign(:mem_series, host_series("memory_percent", opts))
    |> assign(:disk_series, load_disk_series(opts))
    |> assign(
      :docker_series,
      Telemetry.bucketed_series([source: "docker", metric: "containers_running"] ++ opts)
    )
    |> assign(:traefik_series, load_traefik_series(opts))
    |> assign(:series_error, nil)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      assign(socket,
        cpu_series: [],
        mem_series: [],
        disk_series: [],
        docker_series: [],
        traefik_series: [],
        series_error: Exception.message(error)
      )
  end

  defp host_series(metric, opts),
    do: Telemetry.bucketed_series([source: "host", metric: metric] ++ opts)

  # One entry per disk mount seen in the window. Subjects are stored as "disk:<mount>".
  defp load_disk_series(opts) do
    "host"
    |> Telemetry.subjects("disk_percent", opts)
    |> Enum.map(fn subject ->
      mount = String.replace_prefix(subject, "disk:", "")

      series =
        Telemetry.bucketed_series(
          [source: "host", subject: subject, metric: "disk_percent"] ++ opts
        )

      %{mount: mount, series: series}
    end)
  end

  defp load_traefik_series(opts) do
    "traefik"
    |> Telemetry.subjects("requests_total", opts)
    |> Enum.map(fn service ->
      requests =
        Telemetry.bucketed_series(
          [source: "traefik", subject: service, metric: "requests_total"] ++ opts
        )

      errors =
        Telemetry.bucketed_series(
          [source: "traefik", subject: service, metric: "error_count"] ++ opts
        )

      %{
        service: service,
        requests_series: requests,
        requests_total: last_value(requests),
        error_count: last_value(errors)
      }
    end)
    |> Enum.sort_by(& &1.requests_total, :desc)
  end

  # The newest sample's value, not the newest bucket's average.
  defp last_value([]), do: nil
  defp last_value(series), do: List.last(series).last

  # --- Render ---------------------------------------------------------------

  @impl true
  def render(assigns) do
    range =
      if assigns.series_error do
        "Metric history unavailable"
      else
        range_text([
          assigns.cpu_series,
          assigns.mem_series | Enum.map(assigns.disk_series, & &1.series)
        ])
      end

    assigns = assign(assigns, :range, range)

    ~H"""
    <Layouts.app
      flash={@flash}
      page_title={@page_title}
      tenants={@tenants}
      current_user={@current_user}
      notification_count={@notification_count}
      notifications={@notifications}
      system_status={@system_status}
    >
      <div id="telemetry-page" class="flex flex-col gap-6">
        <.page_header id="telemetry-header" title="Telemetry">
          <:fact :if={docker_version(@metrics)}>
            <span id="telemetry-docker-version">Docker {docker_version(@metrics)}</span>
          </:fact>
          <:fact :if={containers_line(@metrics)}>
            <span id="telemetry-containers">{containers_line(@metrics)}</span>
          </:fact>
        </.page_header>

        <div class="hl-range">
          <span id="telemetry-range" class="hl-range-text">
            <.icon name="hero-calendar" class="hl-icon size-4" />{@range}
          </span>
          <.segmented id="telemetry-window" label="Time range">
            <:option
              :for={{label, minutes} <- @windows}
              id={"telemetry-window-#{minutes}"}
              selected={@window_minutes == minutes}
              phx-click="set_window"
              phx-value-minutes={minutes}
            >
              {label}
            </:option>
          </.segmented>
        </div>

        <%!-- Every series is empty while there is an error, so no chart is drawn. --%>
        <.notice
          :if={@series_error}
          id="telemetry-series-error"
          tone="error"
          title="Could not read the metric history"
        >
          The charts and traffic table are read again with the collector's next snapshot.
          <:details>{@series_error}</:details>
        </.notice>

        <.notice
          :if={@metrics && @metrics[:history_error]}
          id="telemetry-history-error"
          tone="error"
          title="Could not save the latest snapshot to the metric history"
        >
          The charts and traffic table stop at the last snapshot saved.
          <:details>{@metrics[:history_error]}</:details>
        </.notice>

        <.notice
          :if={@metrics && @metrics[:prune_error]}
          id="telemetry-prune-error"
          tone="error"
          title={"Could not delete metric samples older than #{@retention_days} days"}
        >
          They stay in the database, and it keeps growing, until the collector's next cleanup succeeds.
          <:details>{@metrics[:prune_error]}</:details>
        </.notice>

        <%= if @metrics do %>
          <section :if={!@series_error} id="telemetry-host">
            <.section_heading id="telemetry-host-heading" title="Host resources" />
            <div class="grid grid-cols-1 lg:grid-cols-2 gap-4 items-start">
              <.percent_card
                id="telemetry-cpu"
                title="CPU"
                series={@cpu_series}
                geometry={half()}
                fill="primary-text"
                range={@range}
                foot_icon="hero-cpu-chip"
                foot="Share of host CPU in use"
              />
              <.percent_card
                id="telemetry-memory"
                title="Memory"
                series={@mem_series}
                geometry={half()}
                fill="info"
                range={@range}
                foot_icon="hero-cube"
                foot="Share of host memory in use"
              />
            </div>
          </section>

          <section :if={@disk_series != []} id="telemetry-disks">
            <.section_heading id="telemetry-disks-heading" title="Disk usage" />
            <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-4 items-start">
              <.percent_card
                :for={{disk, index} <- Enum.with_index(@disk_series)}
                id={"telemetry-disk-#{index}"}
                title={disk.mount}
                series={disk.series}
                geometry={third()}
                fill="info"
                range={@range}
                foot_icon="hero-cube"
                foot="Share of disk in use"
              />
            </div>
          </section>
        <% else %>
          <.notice
            :if={@collector_error}
            id="telemetry-collector-error"
            tone="error"
            title="Could not get a snapshot from the metrics collector"
          >
            Host, Docker and traffic metrics appear once it reports one.
            <:details>{@collector_error}</:details>
          </.notice>
          <.empty_state
            :if={!@series_error && !@collector_error}
            id="telemetry-waiting"
            icon="hero-chart-bar"
            title="Waiting for the metrics collector to report its first snapshot"
          >
            Host, Docker and traffic metrics appear once it does.
          </.empty_state>
        <% end %>

        <section id="telemetry-docker" class="grid grid-cols-1 lg:grid-cols-2 gap-4 items-start">
          <.kv_card
            :if={@metrics}
            id="telemetry-docker-host"
            title="Docker host"
            icon="hero-cube"
            aside={docker_version(@metrics)}
          >
            <.kv_row id="telemetry-docker-running" icon="hero-cube" label="Running">
              {docker_field(@metrics, "ContainersRunning")}
            </.kv_row>
            <.kv_row id="telemetry-docker-total" icon="hero-cube" label="Total">
              {docker_field(@metrics, "Containers")}
            </.kv_row>
            <.kv_row id="telemetry-docker-stopped" icon="hero-cube" label="Stopped">
              {docker_field(@metrics, "ContainersStopped")}
            </.kv_row>
            <.kv_row id="telemetry-docker-images" icon="hero-cube" label="Images">
              {docker_field(@metrics, "Images")}
            </.kv_row>
            <div
              :if={@docker_series != []}
              id="telemetry-docker-running-trend"
              class="border-t border-line px-4 py-3"
            >
              <.sparkline points={@docker_series} color="success" class="w-full h-10" />
            </div>
          </.kv_card>

          <%!-- Volume and image sizes come from the daemon: managed volumes aren't mounted
                into this container, so df can't see them. --%>
          <.kv_card id="telemetry-docker-storage" title="Docker storage" icon="hero-circle-stack">
            <%= case @docker_disk do %>
              <% :loading -> %>
                <p id="telemetry-docker-storage-loading" class="hl-subtle px-4 py-3">
                  Reading Docker disk usage…
                </p>
              <% {:ok, df} -> %>
                <.kv_row id="telemetry-storage-volumes" icon="hero-circle-stack" label="Volumes">
                  {format_bytes(df.volumes.size)}
                </.kv_row>
                <.kv_row id="telemetry-storage-images" icon="hero-circle-stack" label="Images">
                  {format_bytes(df.images.size)}
                </.kv_row>
                <.kv_row
                  id="telemetry-storage-containers"
                  icon="hero-circle-stack"
                  label="Containers"
                >
                  {format_bytes(df.containers.size)}
                </.kv_row>
                <.kv_row
                  id="telemetry-storage-build-cache"
                  icon="hero-circle-stack"
                  label="Build cache"
                >
                  {format_bytes(df.build_cache.size)}
                </.kv_row>
              <% {:error, reason} -> %>
                <div class="p-3">
                  <.notice
                    id="telemetry-docker-storage-error"
                    tone="error"
                    title={docker_disk_error_title(reason)}
                  >
                    Volume, image and build cache sizes can't be read right now. Refresh once the daemon is reachable.
                    <:details>{DockerDisk.error_message(reason)}</:details>
                  </.notice>
                </div>
              <% {:exit, reason} -> %>
                <div class="p-3">
                  <.notice
                    id="telemetry-docker-storage-error"
                    tone="error"
                    title="Could not read Docker disk usage"
                  >
                    The read stopped before the daemon answered. Refresh to read it again.
                    <:details>{Exception.format_exit(reason)}</:details>
                  </.notice>
                </div>
            <% end %>
          </.kv_card>
        </section>

        <section :if={@metrics && !@series_error} id="telemetry-traffic-section">
          <.section_heading id="telemetry-traffic-heading" title="Reverse-proxy traffic">
            <:actions>
              <span :if={@traefik_series != []} id="telemetry-traffic-count" class="hl-subtle">
                {services_count(@traefik_series)}
              </span>
            </:actions>
          </.section_heading>
          <%!-- The table is read from the history, so what was recorded before the scrape
                failed is still listed beneath the error. --%>
          <.notice
            :if={@metrics[:traefik_error]}
            id="telemetry-traffic-error"
            tone="error"
            title="Could not read Traefik's metrics"
          >
            Traffic is recorded again once the metrics collector can scrape Traefik.
            <:details>{TraefikMetrics.error_message(@metrics[:traefik_error])}</:details>
          </.notice>
          <%= if @traefik_series == [] do %>
            <.empty_state
              :if={!@metrics[:traefik_error]}
              id="telemetry-traffic-empty"
              icon="hero-globe-alt"
              title="No traffic metrics yet"
            >
              Traffic appears once Traefik is reachable and serving requests.
            </.empty_state>
          <% else %>
            <.table_well
              id="telemetry-traffic"
              rows={@traefik_series}
              row_id={&"telemetry-traffic-#{&1.service}"}
            >
              <:col :let={svc} label="Service" mono>{svc.service}</:col>
              <:col :let={svc} label="Trend">
                <.sparkline points={svc.requests_series} color="info" class="w-32 h-8" />
              </:col>
              <:col :let={svc} label="Requests" num>{format_count(svc.requests_total)}</:col>
              <:col :let={svc} label="Errors" num>{format_count(svc.error_count)}</:col>
            </.table_well>
          <% end %>
        </section>

        <section id="telemetry-volumes-section">
          <.section_heading id="telemetry-volumes-heading" title="Docker volumes">
            <:actions>
              <span class="hl-row flex-nowrap gap-3">
                <span
                  :if={volume_summary(@docker_disk)}
                  id="telemetry-volumes-summary"
                  class="hl-subtle"
                >
                  {volume_summary(@docker_disk)}
                </span>
                <button
                  id="telemetry-volumes-refresh"
                  type="button"
                  class="hl-btn hl-btn-sm hl-btn-secondary"
                  phx-click="refresh_docker_disk"
                  disabled={@docker_disk == :loading}
                >
                  <.icon
                    name="hero-arrow-path"
                    class={["hl-icon size-3.5", @docker_disk == :loading && "animate-spin"]}
                  />Refresh
                </button>
              </span>
            </:actions>
          </.section_heading>
          <%= case volume_items(@docker_disk) do %>
            <% [] -> %>
              <.empty_state
                id="telemetry-volumes-empty"
                icon="hero-circle-stack"
                title="No Docker volumes"
              >
                Volumes appear here once an app mounts one.
              </.empty_state>
            <% items when is_list(items) -> %>
              <.table_well
                id="telemetry-volumes"
                rows={items}
                row_id={&"telemetry-volume-#{&1.name}"}
              >
                <:col :let={vol} label="Volume">
                  <span class="hl-row flex-nowrap gap-3">
                    <span class="hl-mono">{vol.name}</span>
                    <.state :if={!vol.in_use} tone="subtle">Unused</.state>
                  </span>
                </:col>
                <:col :let={vol} label="Size" num>{format_bytes(vol.size)}</:col>
              </.table_well>
            <% nil -> %>
          <% end %>
        </section>
      </div>
    </Layouts.app>
    """
  end

  # A metric card for one percentage series: the newest sample, the window's max and min
  # sample, and a bar per bucket of samples.
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :series, :list, required: true
  attr :geometry, :map, required: true
  attr :fill, :string, required: true, values: ~w(primary-text info)
  attr :range, :string, required: true
  attr :foot_icon, :string, required: true
  attr :foot, :string, required: true

  defp percent_card(assigns) do
    series = assigns.series

    assigns =
      assigns
      |> assign(:current, format_percent(last_value(series)))
      |> assign(:max, format_percent(series != [] && series |> Enum.map(& &1.max) |> Enum.max()))
      |> assign(:min, format_percent(series != [] && series |> Enum.map(& &1.min) |> Enum.min()))

    ~H"""
    <.metric_card id={@id} title={@title} value={@current}>
      <:figure label="Max">{@max}</:figure>
      <:figure label="Min">{@min}</:figure>
      <:chart>
        <.bar_chart
          id={"#{@id}-chart"}
          series={@series}
          geometry={@geometry}
          fill={@fill}
          label={"#{@title}, #{@range}"}
          tip_label={@title}
        />
      </:chart>
      <:foot icon={@foot_icon}>{@foot}</:foot>
    </.metric_card>
    """
  end

  # One bar per bucket in the series' colour at 55%, as tall as the bucket's average; the
  # hovered bar is drawn at full strength with its value in a tip, which says how many
  # samples were averaged when there was more than one. Gridlines and axis labels are
  # SVG; the bars are HTML laid over the SVG's plot area so each can carry its own hover
  # tip without script. The SVG keeps its aspect ratio, so percentages of its box are plot
  # units.
  attr :id, :string, required: true
  attr :series, :list, required: true
  attr :geometry, :map, required: true
  attr :fill, :string, required: true
  attr :label, :string, required: true
  attr :tip_label, :string, required: true

  defp bar_chart(%{series: []} = assigns) do
    ~H"""
    <p id={@id} class="hl-subtle py-10 text-center">No samples in this window</p>
    """
  end

  defp bar_chart(assigns) do
    %{series: series, geometry: g} = assigns
    max = series |> Enum.map(& &1.value) |> Enum.max() |> nice_max()
    n = length(series)

    bars =
      series
      |> Enum.with_index()
      |> Enum.map(fn {point, index} ->
        %{
          point: point,
          height: Float.round(point.value / max * 100, 2),
          align: tip_align(index, n)
        }
      end)

    assigns =
      assigns
      |> assign(:g, g)
      |> assign(:y_ticks, y_ticks(max, g))
      |> assign(:x_ticks, x_ticks(series, g))
      |> assign(:bars, bars)
      |> assign(:overlay, overlay_style(g))

    ~H"""
    <div id={@id} class="relative">
      <svg
        width={@g.width}
        height={@g.height}
        viewBox={"0 0 #{@g.width} #{@g.height}"}
        class="h-auto"
        role="img"
        aria-label={@label}
      >
        <%= for {y, label} <- @y_ticks do %>
          <line class="hl-gridline" x1={@g.left} x2={@g.width} y1={y} y2={y} />
          <text class="hl-axis" x={@g.left - 6} y={y + 4} text-anchor="end">{label}</text>
        <% end %>
        <text
          :for={{x, anchor, label} <- @x_ticks}
          class="hl-axis"
          x={x}
          y={@g.height - 4}
          text-anchor={anchor}
        >
          {label}
        </text>
      </svg>
      <div class="absolute flex items-end gap-px" style={@overlay} aria-hidden="true">
        <div :for={bar <- @bars} class="group relative h-full min-w-0 flex-1">
          <div
            class={[
              "absolute inset-x-0 bottom-0 rounded-t-[2px] opacity-55 transition-opacity duration-150 group-hover:opacity-100",
              bar_fill(@fill)
            ]}
            style={"height: #{bar.height}%"}
          >
          </div>
          <div class={[
            "hl-tip pointer-events-none bottom-full mb-2 hidden whitespace-nowrap group-hover:block",
            bar.align
          ]}>
            <div class="mb-0.5 font-semibold text-ink">
              {format_tip_time(bar.point.recorded_at)}
            </div>
            <div class="hl-tip-row">{@tip_label}<b>{format_percent(bar.point.value)}</b></div>
            <div :if={bar.point.samples > 1} class="hl-subtle">
              Average of {bar.point.samples} samples
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp half, do: @half
  defp third, do: @third

  defp bar_fill("primary-text"), do: "bg-[var(--primary-text)]"
  defp bar_fill("info"), do: "bg-[var(--info)]"

  defp plot_width(g), do: g.width - g.left

  defp y_of(value, max, g), do: Float.round(g.bottom - value / max * (g.bottom - g.top), 1)

  defp y_ticks(max, g) do
    Enum.map([0, max / 2, max], fn value -> {y_of(value, max, g), "#{trim_number(value)}%"} end)
  end

  # Five labels spread across the samples, each under the bar it names; fewer samples than
  # that get one label each. The first and last sit flush with the plot's edges.
  defp x_ticks(series, g) do
    n = length(series)

    0..4
    |> Enum.map(fn k -> round(k * (n - 1) / 4) end)
    |> Enum.uniq()
    |> Enum.map(fn index ->
      {x, anchor} =
        cond do
          n > 1 and index == 0 -> {g.left, "start"}
          n > 1 and index == n - 1 -> {g.width, "end"}
          true -> {g.left + (index + 0.5) / n * plot_width(g), "middle"}
        end

      {Float.round(x * 1.0, 1), anchor, format_axis_time(Enum.at(series, index).recorded_at)}
    end)
  end

  defp overlay_style(g) do
    "left: #{pct(g.left, g.width)}%; right: 0; top: #{pct(g.top, g.height)}%; " <>
      "bottom: #{pct(g.height - g.bottom, g.height)}%"
  end

  defp pct(part, whole), do: Float.round(part / whole * 100, 3)

  # A tip centred on a bar near either edge would hang off the card, so those tips are
  # pinned to the bar's own edge instead.
  defp tip_align(index, n) do
    cond do
      index < n * 0.15 -> "left-0"
      index >= n * 0.85 -> "right-0"
      true -> "left-1/2 -translate-x-1/2"
    end
  end

  # The smallest of 1, 2, 2.5 or 5 times a power of ten that holds the peak, so the
  # gridlines land on round numbers.
  defp nice_max(peak) when peak <= 0, do: 1

  defp nice_max(peak) do
    magnitude = :math.pow(10, Float.floor(:math.log10(peak)))
    step = Enum.find([1, 2, 2.5, 5, 10], &(&1 * magnitude >= peak))
    step * magnitude
  end

  defp trim_number(value) do
    rounded = Float.round(value * 1.0, 1)
    if rounded == Float.round(rounded), do: to_string(trunc(rounded)), else: to_string(rounded)
  end

  # The span from the oldest to the newest sample drawn in any chart: the selected window,
  # or less of it when the samples start later. Samples are stored in UTC, so the range
  # says so.
  defp range_text(series_list) do
    case series_list |> Enum.concat() |> Enum.flat_map(&[&1.first_at, &1.recorded_at]) do
      [] ->
        "Waiting for the first samples"

      times ->
        first = Enum.min(times, DateTime)
        last = Enum.max(times, DateTime)
        "#{format_range_time(first)} – #{format_range_time(last)} UTC"
    end
  end

  defp format_range_time(dt), do: Calendar.strftime(dt, "%b %-d, %H:%M")
  defp format_tip_time(dt), do: Calendar.strftime(dt, "%b %-d, %H:%M:%S")
  defp format_axis_time(dt), do: Calendar.strftime(dt, "%H:%M")

  # --- Formatting -----------------------------------------------------------

  defp docker_field(%{docker: docker}, key) when is_map(docker), do: Map.get(docker, key, "—")
  defp docker_field(_, _), do: "—"

  defp docker_version(%{docker: %{"ServerVersion" => version}})
       when is_binary(version) and version != "",
       do: version

  defp docker_version(_metrics), do: nil

  defp containers_line(%{docker: %{"ContainersRunning" => running, "Containers" => total}})
       when is_integer(running) and is_integer(total),
       do: "#{running} of #{total} containers running"

  defp containers_line(_metrics), do: nil

  defp services_count([_one]), do: "1 service"
  defp services_count(services), do: "#{length(services)} services"

  # The daemon not answering is told apart from a daemon that answered with an error.
  defp docker_disk_error_title({:connection_error, _reason}), do: "Docker daemon unavailable"
  defp docker_disk_error_title(_reason), do: "Could not read Docker disk usage"

  defp volume_items({:ok, df}), do: df.volumes.items
  defp volume_items(_docker_disk), do: nil

  defp volume_summary({:ok, df}) do
    "#{df.volumes.count} volumes · #{df.volumes.active} in use · " <>
      "#{format_bytes(df.volumes.reclaimable)} reclaimable"
  end

  defp volume_summary(_docker_disk), do: nil

  defp format_percent(n) when is_number(n), do: "#{Float.round(n * 1.0, 1)}%"
  defp format_percent(_), do: "—"

  defp format_count(n) when is_number(n) do
    cond do
      n >= 1_000_000 -> "#{Float.round(n / 1_000_000, 1)}M"
      n >= 1_000 -> "#{Float.round(n / 1_000, 1)}K"
      true -> "#{trunc(n)}"
    end
  end

  defp format_count(_), do: "—"

  defp format_bytes(bytes) when is_number(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 1)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 1)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 1)} KB"
      true -> "#{trunc(bytes)} B"
    end
  end

  defp format_bytes(_), do: "—"
end
