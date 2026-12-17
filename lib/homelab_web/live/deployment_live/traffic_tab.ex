defmodule HomelabWeb.DeploymentLive.TrafficTab do
  @moduledoc """
  The Traffic tab of a deployment: Traefik's counters for the deployment's routers,
  as window totals with per-minute charts, then the lifetime counters Traefik keeps
  since its last restart and a per-route breakdown.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components, only: [format_bytes: 1]

  alias Homelab.Deployments.Access
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.System.TraefikMetrics

  # Plot geometry in viewBox units, taken from the board: the full-width Requests chart
  # and the half-width charts beside each other under it.
  @wide %{width: 1086, height: 160, left: 36, top: 8, bottom: 138}
  @half %{width: 518, height: 122, left: 40, top: 8, bottom: 102}

  attr :deployment, :map, required: true
  attr :traffic, :map, required: true

  attr :traffic_error, :string,
    required: true,
    doc: "why the metric history could not be read, or nil"

  attr :traefik_error, :string,
    required: true,
    doc: "why Traefik's metrics could not be scraped, or nil"

  attr :metrics_collector_error, :string,
    required: true,
    doc: "why the metrics collector could not answer, or nil"

  attr :history_error, :string,
    required: true,
    doc: "why the collector's latest snapshot could not be saved to the metric history, or nil"

  attr :traffic_windows, :list, required: true
  attr :traffic_window, :integer, required: true

  def tab(assigns) do
    assigns =
      assigns
      |> assign(:exposure, Access.effective_exposure(assigns.deployment))
      |> assign(:host_bindings, SpecBuilder.host_bindings(assigns.deployment))

    ~H"""
    <div id="traffic-tab" class="flex flex-col gap-6">
      <.page_header id="traffic-header" title="Traffic">
        <:fact :if={@deployment.domain not in [nil, ""]} class="hl-mono">
          <span id="traffic-domain">{@deployment.domain}</span>
        </:fact>
        <:fact><span id="traffic-exposure">{exposure_label(@exposure)}</span></:fact>
      </.page_header>

      <%!-- `traffic` is nil while there is an error, so no figure or chart is drawn. --%>
      <.notice
        :if={@traffic_error}
        id="traffic-error"
        tone="error"
        title="Could not read the traffic history"
      >
        The window figures and charts are read again with the metrics collector's next snapshot.
        <:details>{@traffic_error}</:details>
      </.notice>

      <.notice
        :if={@metrics_collector_error}
        id="traffic-collector-error"
        tone="error"
        title="Could not get a snapshot from the metrics collector"
      >
        The window figures and charts stop at the last snapshot it recorded.
        <:details>{@metrics_collector_error}</:details>
      </.notice>

      <.notice
        :if={@history_error}
        id="traffic-history-error"
        tone="error"
        title="Could not save the latest snapshot to the metric history"
      >
        The window figures and charts stop at the last snapshot saved.
        <:details>{@history_error}</:details>
      </.notice>

      <%!-- The counters since Traefik last restarted come from this scrape, so they are not
            drawn while it fails; the window figures come from the history. --%>
      <.notice
        :if={@traefik_error}
        id="traffic-traefik-error"
        tone="error"
        title="Could not read Traefik's metrics"
      >
        The counters since Traefik last restarted are read again with the metrics collector's next snapshot.
        <:details>{@traefik_error}</:details>
      </.notice>

      <%= if @traffic do %>
        <%!-- Window figures are DIFFS of Traefik's counters across the selected window,
              not the counters themselves. --%>
        <section id="traffic-window-figures" class="flex flex-col gap-4">
          <div class="hl-range">
            <span id="traffic-range" class="hl-range-text">
              <.icon name="hero-calendar" class="hl-icon size-4" />{range_text(@traffic)}
            </span>
            <.segmented id="traffic-window" label="Time range">
              <:option
                :for={{label, minutes} <- @traffic_windows}
                id={"traffic-window-#{minutes}"}
                selected={@traffic_window == minutes}
                phx-click="set_traffic_window"
                phx-value-minutes={minutes}
              >
                {label}
              </:option>
            </.segmented>
          </div>

          <.metric_card
            id="traffic-requests"
            title="Requests"
            value={format_traffic_number(@traffic.window_requests)}
          >
            <:figure label="Per minute">{format_per_minute(@traffic.requests_per_minute)}</:figure>
            <:figure label="Average response">{format_latency(@traffic.window_latency_ms)}</:figure>
            <:chart>
              <.bar_chart
                id="traffic-requests-chart"
                series={@traffic.requests_series}
                geometry={wide()}
                tone="info"
                label={"Requests per minute, #{range_text(@traffic)}"}
                tip_label="Requests per minute"
                also={[{"Errors per minute", by_time(@traffic.errors_series)}]}
              />
            </:chart>
            <:foot :if={@host_bindings != []}>
              <span id="traffic-proxy-only">{proxy_only_line(@host_bindings)}</span>
            </:foot>
          </.metric_card>

          <div class="grid grid-cols-1 lg:grid-cols-2 gap-4 items-start">
            <.metric_card
              id="traffic-errors"
              title="Errors"
              value={format_traffic_number(@traffic.window_errors)}
            >
              <:figure label="Rate">{format_percent(@traffic.window_error_rate)}</:figure>
              <:chart>
                <.bar_chart
                  id="traffic-errors-chart"
                  series={@traffic.errors_series}
                  geometry={half()}
                  tone="error"
                  label={"Errors per minute, #{range_text(@traffic)}"}
                  tip_label="Errors per minute"
                  also={[]}
                />
              </:chart>
              <:foot>Responses with a 4xx or 5xx code</:foot>
            </.metric_card>

            <.metric_card
              id="traffic-transferred"
              title="Data sent"
              value={format_bytes(@traffic.window_bytes_out)}
            >
              <:figure label="Received">{format_bytes(@traffic.window_bytes_in)}</:figure>
              <:chart>
                <.line_chart
                  id="traffic-transferred-chart"
                  series={@traffic.bytes_out_series}
                  geometry={half()}
                  label={"Bytes sent per minute, #{range_text(@traffic)}"}
                />
              </:chart>
            </.metric_card>
          </div>
        </section>

        <%= if @traffic.seen? do %>
          <%!-- Traefik only breaks requests down by code, latency, method and protocol in
                the totals it exposes, so these are lifetime counters and cannot follow the
                window selector above. --%>
          <section :if={!@traefik_error} id="traffic-response-mix">
            <.section_heading id="traffic-lifetime-heading" title="Since Traefik last restarted">
              <:actions>
                <span id="traffic-lifetime-total" class="hl-subtle">
                  {format_traffic_number(@traffic.total.requests_total)} requests
                </span>
              </:actions>
            </.section_heading>

            <div class="grid grid-cols-1 lg:grid-cols-2 gap-4 items-start">
              <.kv_card
                :if={map_size(@traffic.total.status_breakdown) > 0}
                id="traffic-responses"
                title="Responses"
                icon="hero-check-circle"
              >
                <div
                  :for={{code, count} <- status_segments(@traffic.total)}
                  id={"traffic-status-#{code}"}
                  class="hl-kv-row"
                >
                  <span class="hl-kv-key">
                    <.state tone={status_tone(code)}>{status_label(code)}</.state>
                  </span>
                  <span class="hl-kv-value">{format_traffic_number(count)}</span>
                </div>
              </.kv_card>

              <.kv_card
                :if={latency_bands(@traffic.total) != []}
                id="traffic-latency"
                title="Response time"
                icon="hero-clock"
                aside={"Average #{format_latency(TraefikMetrics.mean_latency_ms(@traffic.total))}"}
              >
                <.kv_row :for={{label, count} <- latency_bands(@traffic.total)} label={label}>
                  {format_traffic_number(count)}
                </.kv_row>
              </.kv_card>

              <.kv_card
                :if={map_size(@traffic.total.method_breakdown) > 0}
                id="traffic-methods"
                title="Methods"
                icon="hero-arrows-right-left"
              >
                <div
                  :for={{method, count} <- sorted_breakdown(@traffic.total.method_breakdown)}
                  id={"traffic-method-#{method}"}
                  class="hl-kv-row"
                >
                  <span class="hl-kv-key"><span class="hl-mono">{method}</span></span>
                  <span class="hl-kv-value">{format_traffic_number(count)}</span>
                </div>
              </.kv_card>

              <.kv_card
                :if={map_size(@traffic.total.protocol_breakdown) > 0}
                id="traffic-protocols"
                title="Protocols"
                icon="hero-signal"
              >
                <.kv_row
                  :for={{protocol, count} <- sorted_breakdown(@traffic.total.protocol_breakdown)}
                  label={protocol_label(protocol)}
                >
                  {format_traffic_number(count)}
                </.kv_row>
              </.kv_card>
            </div>
          </section>
        <% else %>
          <.empty_state
            :if={!@traefik_error}
            id="traffic-unseen"
            icon="hero-chart-bar"
            title={"Traefik has not reported anything for #{if length(@traffic.routes) == 1, do: "this route", else: "these routes"} yet"}
          >
            Counters appear once the proxy serves a request; if the app is live and this
            stays empty, the router is probably not the one Traefik is using.
          </.empty_state>
        <% end %>

        <%!-- Each router is metered separately, so a deployment whose labels define more
              than one is only fully described route by route. --%>
        <section
          :if={length(@traffic.routes) > 1 && !@traefik_error}
          id="traffic-routes-section"
        >
          <.section_heading id="traffic-routes-heading" title="Routes">
            <:actions><span class="hl-subtle">Since Traefik last restarted</span></:actions>
          </.section_heading>
          <.table_well
            id="traffic-routes"
            rows={@traffic.routes}
            row_id={&"traffic-route-#{&1.name}"}
          >
            <:col :let={route} label="Route">
              {route.host}<span :if={route.path} class="hl-subtle">{route.path}</span>
            </:col>
            <:col :let={route} label="Router" mono>{route.subject || route.name}</:col>
            <:col :let={route} label="Kind">{route_kind_label(route.kind)}</:col>
            <:col :let={route} label="Requests" num>
              {format_traffic_number(route.stats.requests_total)}
            </:col>
            <:col :let={route} label="Errors" num>
              {format_traffic_number(route.stats.error_count)}
            </:col>
            <:col :let={route} label="Sent" num>
              {format_bytes(route.stats.responses_bytes_total)}
            </:col>
          </.table_well>
        </section>
      <% else %>
        <.empty_state
          :if={!@traffic_error}
          id="traffic-unavailable"
          icon="hero-globe-alt"
          title={no_traffic_reason(@deployment, @exposure)}
        >
          Traffic metrics require a domain and reverse proxy routing.
        </.empty_state>
      <% end %>
    </div>
    """
  end

  defp wide, do: @wide
  defp half, do: @half

  # One bar per bucket of samples, in the tone's colour at 55%; the hovered bar is drawn
  # at full strength with its values in a tip, which says how many samples the bucket's
  # average rate spans when there was more than one. Gridlines and axis labels are SVG;
  # the bars are HTML laid over the SVG's plot area so each can carry its own hover tip
  # without script. The SVG keeps its aspect ratio, so percentages of its box are plot
  # units.
  attr :id, :string, required: true
  attr :series, :list, required: true
  attr :geometry, :map, required: true
  attr :tone, :string, required: true, values: ~w(info error)
  attr :label, :string, required: true
  attr :tip_label, :string, required: true
  attr :also, :list, required: true, doc: "`{label, %{recorded_at => value}}` rows for the tip"

  defp bar_chart(%{series: []} = assigns), do: no_samples(assigns)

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
      |> assign(:y_ticks, y_ticks(max, g, &format_rate_tick/1))
      |> assign(
        :x_ticks,
        x_ticks(series, g, fn index -> g.left + (index + 0.5) / n * plot_width(g) end)
      )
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
        <.axes g={@g} y_ticks={@y_ticks} x_ticks={@x_ticks} />
      </svg>
      <div class="absolute flex items-end gap-px" style={@overlay} aria-hidden="true">
        <div :for={bar <- @bars} class="group relative h-full min-w-0 flex-1">
          <div
            class={[
              "absolute inset-x-0 bottom-0 rounded-t-[2px] opacity-55 transition-opacity duration-150 group-hover:opacity-100",
              bar_fill(@tone)
            ]}
            style={"height: #{bar.height}%"}
          >
          </div>
          <div class={[
            "hl-tip pointer-events-none bottom-full mb-2 hidden whitespace-nowrap group-hover:block",
            bar.align
          ]}>
            <div class="mb-0.5 font-semibold text-[var(--ink)]">
              {format_tip_time(bar.point.recorded_at)}
            </div>
            <div class="hl-tip-row">{@tip_label}<b>{format_rate_tick(bar.point.value)}</b></div>
            <%= for {label, values} <- @also, Map.has_key?(values, bar.point.recorded_at) do %>
              <div class="hl-tip-row">
                {label}<b>{format_rate_tick(Map.fetch!(values, bar.point.recorded_at))}</b>
              </div>
            <% end %>
            <div :if={bar.point.samples > 1} class="hl-subtle">
              Average of {bar.point.samples} samples
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :series, :list, required: true
  attr :geometry, :map, required: true
  attr :label, :string, required: true

  defp line_chart(%{series: []} = assigns), do: no_samples(assigns)

  defp line_chart(assigns) do
    %{series: series, geometry: g} = assigns
    peak = series |> Enum.map(& &1.value) |> Enum.max()
    unit = byte_unit(peak)
    max = nice_max(peak / unit.size) * unit.size
    n = length(series)

    x_of = fn index ->
      if n == 1, do: g.left + plot_width(g), else: g.left + index / (n - 1) * plot_width(g)
    end

    points =
      series
      |> Enum.with_index()
      |> Enum.map(fn {point, index} ->
        {Float.round(x_of.(index) * 1.0, 1), y_of(point.value, max, g)}
      end)

    assigns =
      assigns
      |> assign(:g, g)
      |> assign(:y_ticks, y_ticks(max, g, &format_byte_tick(&1, unit)))
      |> assign(:x_ticks, x_ticks(series, g, x_of))
      |> assign(:path, "M" <> Enum.map_join(points, "L", fn {x, y} -> "#{x},#{y}" end))
      |> assign(:single, if(n == 1, do: List.first(points)))

    ~H"""
    <div id={@id}>
      <svg
        width={@g.width}
        height={@g.height}
        viewBox={"0 0 #{@g.width} #{@g.height}"}
        class="h-auto"
        role="img"
        aria-label={@label}
      >
        <.axes g={@g} y_ticks={@y_ticks} x_ticks={@x_ticks} />
        <path
          :if={!@single}
          d={@path}
          fill="none"
          style="stroke: var(--info)"
          stroke-width="2"
          stroke-linejoin="round"
          stroke-linecap="round"
        />
        <circle
          :if={@single}
          cx={elem(@single, 0)}
          cy={elem(@single, 1)}
          r="3"
          style="fill: var(--info)"
        />
      </svg>
    </div>
    """
  end

  attr :g, :map, required: true
  attr :y_ticks, :list, required: true
  attr :x_ticks, :list, required: true

  defp axes(assigns) do
    ~H"""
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
    """
  end

  defp no_samples(assigns) do
    ~H"""
    <p id={@id} class="hl-subtle py-10 text-center">No samples in this window</p>
    """
  end

  defp plot_width(g), do: g.width - g.left

  defp y_of(value, max, g), do: Float.round(g.bottom - value / max * (g.bottom - g.top), 1)

  defp y_ticks(max, g, format) do
    Enum.map([0, max / 2, max], fn value -> {y_of(value, max, g), format.(value)} end)
  end

  # Five labels spread across the samples, each at the sample it names; fewer samples
  # than that get one label each.
  defp x_ticks(series, g, x_of) do
    n = length(series)

    0..4
    |> Enum.map(fn k -> round(k * (n - 1) / 4) end)
    |> Enum.uniq()
    |> Enum.map(fn index ->
      {x, anchor} = x_tick_position(index, n, g, x_of)
      {Float.round(x * 1.0, 1), anchor, format_axis_time(Enum.at(series, index).recorded_at)}
    end)
  end

  # The first and last labels sit flush with the plot's edges, as on the board.
  defp x_tick_position(0, n, g, _x_of) when n > 1, do: {g.left, "start"}
  defp x_tick_position(index, n, g, _x_of) when n > 1 and index == n - 1, do: {g.width, "end"}
  defp x_tick_position(index, _n, _g, x_of), do: {x_of.(index), "middle"}

  defp overlay_style(g) do
    "left: #{pct(g.left, g.width)}%; right: 0; top: #{pct(g.top, g.height)}%; " <>
      "bottom: #{pct(g.height - g.bottom, g.height)}%"
  end

  defp pct(part, whole), do: Float.round(part / whole * 100, 3)

  defp bar_fill("info"), do: "bg-[var(--info)]"
  defp bar_fill("error"), do: "bg-[var(--error)]"

  # A tip centred on a bar near either edge would hang off the card, so those tips are
  # pinned to the bar's own edge instead.
  defp tip_align(index, n) do
    cond do
      index < n * 0.15 -> "left-0"
      index >= n * 0.85 -> "right-0"
      true -> "left-1/2 -translate-x-1/2"
    end
  end

  defp by_time(series), do: Map.new(series, &{&1.recorded_at, &1.value})

  # The smallest of 1, 2, 2.5 or 5 times a power of ten that holds the peak, so the
  # gridlines land on round numbers.
  defp nice_max(peak) when peak <= 0, do: 1

  defp nice_max(peak) do
    magnitude = :math.pow(10, Float.floor(:math.log10(peak)))
    step = Enum.find([1, 2, 2.5, 5, 10], &(&1 * magnitude >= peak))
    step * magnitude
  end

  defp byte_unit(peak) do
    [{"GB", 1_073_741_824}, {"MB", 1_048_576}, {"KB", 1024}]
    |> Enum.find({"B", 1}, fn {_name, size} -> peak >= size end)
    |> then(fn {name, size} -> %{name: name, size: size} end)
  end

  defp format_byte_tick(value, unit), do: "#{trim_number(value / unit.size)} #{unit.name}"

  defp format_rate_tick(value) when value >= 1_000, do: format_traffic_number(value)
  defp format_rate_tick(value), do: trim_number(value)

  defp trim_number(value) do
    rounded = Float.round(value * 1.0, 1)
    if rounded == Float.round(rounded), do: to_string(trunc(rounded)), else: to_string(rounded)
  end

  # Samples are stored in UTC, so the range says so.
  defp range_text(%{covered_seconds: seconds}) when seconds <= 0,
    do: "Waiting for the first samples"

  defp range_text(%{requests_series: []}), do: "Waiting for the first samples"

  # `covered_seconds` sums the gaps between consecutive samples, so the first sample sits
  # exactly that far before the last one.
  defp range_text(traffic) do
    last = List.last(traffic.requests_series).recorded_at
    first = DateTime.add(last, -round(traffic.covered_seconds), :second)
    "#{format_range_time(first)} – #{format_range_time(last)} UTC"
  end

  defp format_range_time(dt), do: Calendar.strftime(dt, "%b %-d, %H:%M")
  defp format_tip_time(dt), do: Calendar.strftime(dt, "%b %-d, %H:%M:%S")
  defp format_axis_time(dt), do: Calendar.strftime(dt, "%H:%M")

  # Ports bound on the host bypass Traefik, so their traffic never reaches these counters.
  defp proxy_only_line(bindings) do
    ports = Enum.map(bindings, &binding_label/1)
    verb = if length(ports) == 1, do: "is", else: "are"
    "Through the proxy only · #{Enum.join(ports, ", ")} #{verb} not counted"
  end

  defp binding_label(%{host_ip: ip} = binding) when is_binary(ip) and ip != "",
    do: "#{ip}:#{binding.external}/#{binding.protocol}"

  defp binding_label(binding), do: "#{binding.external}/#{binding.protocol}"

  defp exposure_label(:public), do: "Public"
  defp exposure_label(:sso_protected), do: "SSO"
  defp exposure_label(:private), do: "LAN only"
  defp exposure_label(:host), do: "Host ports"
  defp exposure_label(:host_network), do: "Host network"
  defp exposure_label(:service), do: "Internal only"

  defp format_traffic_number(n) when is_number(n) and n >= 1_000_000,
    do: "#{Float.round(n / 1_000_000, 1)}M"

  defp format_traffic_number(n) when is_number(n) and n >= 1_000,
    do: "#{Float.round(n / 1_000, 1)}K"

  # Window totals are diffs of float-valued samples, so this arrives as 43.0 rather
  # than 43. A request count is a whole number either way.
  defp format_traffic_number(n) when is_number(n), do: to_string(round(n))
  defp format_traffic_number(_), do: "0"

  defp format_per_minute(rpm) when is_number(rpm) and rpm >= 10, do: to_string(round(rpm))
  defp format_per_minute(rpm) when is_number(rpm), do: trim_number(rpm)

  # Error rates worth noticing are often well under one percent, which one decimal
  # place would round to zero.
  defp format_percent(value) when is_number(value) and value > 0 and value < 1,
    do: "#{Float.round(value * 1.0, 2)}%"

  defp format_percent(value) when is_number(value), do: "#{trim_number(value)}%"

  defp format_latency(ms) when is_number(ms) and ms >= 1_000,
    do: "#{Float.round(ms / 1_000, 2)} s"

  defp format_latency(ms) when is_number(ms) and ms >= 1, do: "#{round(ms)} ms"
  defp format_latency(ms) when is_number(ms) and ms > 0, do: "<1 ms"
  defp format_latency(_), do: "—"

  # Codes sort as numbers, not as strings -- otherwise "1000" would land between
  # "100" and "200". Upgraded connections (`code="0"`) have no status, so they go last.
  defp status_segments(stats) do
    Enum.sort_by(stats.status_breakdown, fn {code, _} ->
      case Integer.parse(to_string(code)) do
        {0, ""} -> 1_000_000
        {n, _} -> n
        :error -> 999_999
      end
    end)
  end

  # Traefik records `code="0"` for a connection that never produced an HTTP status --
  # in practice a websocket that was upgraded and held open. Labelling it "0" reads
  # like a bug; labelling it as what it is does not.
  defp status_label("0"), do: "Upgraded"
  defp status_label(code), do: to_string(code)

  defp status_tone("0"), do: "subtle"

  defp status_tone(code) when is_binary(code) do
    cond do
      String.starts_with?(code, "2") -> "success"
      String.starts_with?(code, "3") -> "info"
      String.starts_with?(code, "4") -> "warning"
      String.starts_with?(code, "5") -> "error"
      true -> "subtle"
    end
  end

  defp status_tone(_), do: "subtle"

  # The bands, or none when no request has been measured at all.
  defp latency_bands(stats) do
    bands = TraefikMetrics.latency_histogram(stats)
    if Enum.any?(bands, fn {_label, count} -> count > 0 end), do: bands, else: []
  end

  defp sorted_breakdown(breakdown) do
    Enum.sort_by(breakdown, fn {_key, count} -> -count end)
  end

  # Traefik's `protocol` label values, as their names are written.
  defp protocol_label("http"), do: "HTTP"
  defp protocol_label("sse"), do: "Server-sent events"
  defp protocol_label("websocket"), do: "WebSocket"
  defp protocol_label("grpc"), do: "gRPC"
  defp protocol_label("grpc-web"), do: "gRPC-Web"
  defp protocol_label(protocol), do: to_string(protocol)

  defp route_kind_label(:primary), do: "Host"
  defp route_kind_label(:host), do: "Alias"
  defp route_kind_label(:path), do: "Path"

  defp no_traffic_reason(%{domain: domain}, _exposure) when domain in [nil, ""],
    do: "No domain configured for this deployment."

  defp no_traffic_reason(_deployment, exposure) do
    "This deployment is not routed through the proxy " <>
      "(#{exposure} access), so Traefik never sees its requests."
  end
end
