defmodule HomelabWeb.DeploymentLive.TrafficTab do
  @moduledoc """
  The Traffic tab of a deployment: Traefik's counters for the deployment's routers,
  as window totals and per-minute charts, plus the lifetime response mix and a
  per-route breakdown.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components

  alias Homelab.Deployments.Access
  alias Homelab.System.TraefikMetrics

  attr :deployment, :map, required: true
  attr :traffic, :map, required: true
  attr :traffic_windows, :list, required: true
  attr :traffic_window, :integer, required: true

  def tab(assigns) do
    ~H"""
    <div id="traffic-tab" class="space-y-4">
      <%= if @traffic do %>
        <%!-- Window totals. These are DIFFS of Traefik's counters across the selected
              window, not the counters themselves -- "1.2K requests in the last 30m"
              rather than "1.2K requests since the proxy last restarted". --%>
        <div class="rounded-lg bg-base-100 border border-base-content/5 overflow-hidden">
          <div class="flex items-center justify-between gap-3 px-4 py-3 border-b border-base-content/5">
            <div>
              <h3 class="text-sm font-semibold text-base-content">Traffic</h3>
              <p class="text-[11px] text-base-content/40 mt-0.5">
                {traffic_coverage_label(@traffic)}
              </p>
            </div>
            <div class="flex rounded-lg bg-base-200/60 p-0.5" id="traffic-window">
              <button
                :for={{label, minutes} <- @traffic_windows}
                type="button"
                phx-click="set_traffic_window"
                phx-value-minutes={minutes}
                class={[
                  "px-2.5 py-1 text-xs font-medium rounded-md transition-colors duration-150",
                  if(@traffic_window == minutes,
                    do: "bg-base-100 text-base-content shadow-sm",
                    else: "text-base-content/50 hover:text-base-content"
                  )
                ]}
              >
                {label}
              </button>
            </div>
          </div>

          <div class="grid grid-cols-2 md:grid-cols-4 divide-x divide-y md:divide-y-0 divide-base-content/5">
            <div class="p-4" id="traffic-requests">
              <p class="text-xs text-base-content/40 uppercase tracking-wider mb-1">Requests</p>
              <p
                id="traffic-requests-value"
                class="text-2xl font-bold text-base-content tracking-tight"
              >
                {format_traffic_number(@traffic.window_requests)}
              </p>
              <p class="text-[11px] text-base-content/35 mt-0.5">
                {format_rate(@traffic.requests_per_minute)}
              </p>
              <.sparkline
                points={@traffic.requests_series}
                color="primary"
                class="w-full h-8 mt-2"
              />
            </div>

            <div class="p-4" id="traffic-errors">
              <p class="text-xs text-base-content/40 uppercase tracking-wider mb-1">Errors</p>
              <p
                id="traffic-errors-value"
                class={[
                  "text-2xl font-bold tracking-tight",
                  if(@traffic.window_errors > 0, do: "text-error", else: "text-base-content")
                ]}
              >
                {format_traffic_number(@traffic.window_errors)}
              </p>
              <p class="text-[11px] text-base-content/35 mt-0.5">
                {format_percent_1(@traffic.window_error_rate)} of requests
              </p>
              <.sparkline points={@traffic.errors_series} color="error" class="w-full h-8 mt-2" />
            </div>

            <div class="p-4" id="traffic-latency">
              <p class="text-xs text-base-content/40 uppercase tracking-wider mb-1">
                Avg latency
              </p>
              <p
                id="traffic-latency-value"
                class="text-2xl font-bold text-base-content tracking-tight"
              >
                {format_latency(@traffic.window_latency_ms)}
              </p>
              <p class="text-[11px] text-base-content/35 mt-0.5">
                lifetime {format_latency(TraefikMetrics.mean_latency_ms(@traffic.total))}
              </p>
            </div>

            <div class="p-4" id="traffic-transferred">
              <p class="text-xs text-base-content/40 uppercase tracking-wider mb-1">
                Transferred
              </p>
              <p
                id="traffic-transferred-value"
                class="text-2xl font-bold text-base-content tracking-tight"
              >
                {format_bytes(@traffic.window_bytes_out)}
              </p>
              <p class="text-[11px] text-base-content/35 mt-0.5">
                out · {format_bytes(@traffic.window_bytes_in)} in
              </p>
              <.sparkline points={@traffic.bytes_out_series} color="info" class="w-full h-8 mt-2" />
            </div>
          </div>
        </div>

        <%= if @traffic.seen? do %>
          <div class="grid grid-cols-1 lg:grid-cols-2 gap-4">
            <.area_chart
              series={@traffic.requests_series}
              label="Requests per minute"
              color="primary"
              format={&format_chart_rate/1}
            />
            <.area_chart
              series={@traffic.errors_series}
              label="Errors per minute"
              color="error"
              format={&format_chart_rate/1}
            />
          </div>

          <%!-- Everything below is a LIFETIME counter. Traefik only breaks requests
                down by code/method/latency in the totals it exposes, so these cannot
                follow the window selector above, and saying so beats implying they do. --%>
          <div
            id="traffic-response-mix"
            class="rounded-lg bg-base-100 border border-base-content/5 overflow-hidden"
          >
            <div class="px-4 py-3 border-b border-base-content/5">
              <h3 class="text-sm font-semibold text-base-content">Response mix</h3>
              <p id="traffic-lifetime-total" class="text-[11px] text-base-content/40 mt-0.5">
                Totals since Traefik last restarted — {format_traffic_number(
                  @traffic.total.requests_total
                )} requests
              </p>
            </div>

            <div class="p-4 space-y-5">
              <div :if={map_size(@traffic.total.status_breakdown) > 0}>
                <div class="flex h-2 rounded-full overflow-hidden bg-base-200">
                  <div
                    :for={{code, count} <- status_segments(@traffic.total)}
                    class={status_code_fill(code)}
                    style={"width: #{segment_width(count, @traffic.total.requests_total)}%"}
                    title={"#{code}: #{count}"}
                  >
                  </div>
                </div>
                <div class="flex flex-wrap gap-x-5 gap-y-2 mt-3">
                  <div
                    :for={{code, count} <- status_segments(@traffic.total)}
                    class="flex items-center gap-2"
                  >
                    <span class={["size-2 rounded-full shrink-0", status_code_fill(code)]}></span>
                    <span class="text-xs font-medium text-base-content">
                      {status_label(code)}
                    </span>
                    <span class="text-xs text-base-content/40 tabular-nums">
                      {format_traffic_number(count)}
                    </span>
                  </div>
                </div>
              </div>

              <div :if={latency_bands(@traffic.total) != []}>
                <p class="text-xs font-semibold text-base-content/50 uppercase tracking-wider mb-2">
                  Latency distribution
                </p>
                <div class="space-y-1.5">
                  <div
                    :for={{label, count, share} <- latency_bands(@traffic.total)}
                    class="flex items-center gap-3"
                  >
                    <span class="w-24 shrink-0 text-xs text-base-content/50 tabular-nums text-right">
                      {label}
                    </span>
                    <div class="flex-1 h-2 rounded-full bg-base-200 overflow-hidden">
                      <div
                        class="h-full rounded-full bg-primary/70 transition-all duration-500"
                        style={"width: #{share}%"}
                      >
                      </div>
                    </div>
                    <span class="w-16 shrink-0 text-xs text-base-content/40 tabular-nums">
                      {format_traffic_number(count)}
                    </span>
                  </div>
                </div>
              </div>

              <div class="flex flex-wrap gap-6">
                <div :if={map_size(@traffic.total.method_breakdown) > 0}>
                  <p class="text-xs font-semibold text-base-content/50 uppercase tracking-wider mb-2">
                    Methods
                  </p>
                  <div class="flex flex-wrap gap-1.5">
                    <span
                      :for={{method, count} <- sorted_breakdown(@traffic.total.method_breakdown)}
                      class="inline-flex items-center gap-1.5 rounded-md bg-base-200/70 px-2 py-1"
                    >
                      <span class="text-[11px] font-semibold text-base-content">{method}</span>
                      <span class="text-[11px] text-base-content/40 tabular-nums">
                        {format_traffic_number(count)}
                      </span>
                    </span>
                  </div>
                </div>

                <div :if={map_size(@traffic.total.protocol_breakdown) > 0}>
                  <p class="text-xs font-semibold text-base-content/50 uppercase tracking-wider mb-2">
                    Protocols
                  </p>
                  <div class="flex flex-wrap gap-1.5">
                    <span
                      :for={
                        {protocol, count} <-
                          sorted_breakdown(@traffic.total.protocol_breakdown)
                      }
                      class="inline-flex items-center gap-1.5 rounded-md bg-base-200/70 px-2 py-1"
                    >
                      <span class="text-[11px] font-semibold text-base-content">{protocol}</span>
                      <span class="text-[11px] text-base-content/40 tabular-nums">
                        {format_traffic_number(count)}
                      </span>
                    </span>
                  </div>
                </div>
              </div>
            </div>
          </div>
        <% else %>
          <div
            id="traffic-unseen"
            class="rounded-lg bg-base-100 border border-base-content/5 p-8 text-center"
          >
            <.icon name="hero-chart-bar" class="size-8 text-base-content/15 mx-auto mb-3" />
            <p class="text-sm text-base-content/50">
              Traefik has not reported anything for {if length(@traffic.routes) == 1,
                do: "this route",
                else: "these routes"} yet.
            </p>
            <p class="text-xs text-base-content/30 mt-1">
              Counters appear once the proxy serves a request; if the app is live and this
              stays empty, the router is probably not the one Traefik is using.
            </p>
          </div>
        <% end %>

        <%!-- Each router is metered separately, so a deployment whose labels define more
              than one is only fully described route by route. --%>
        <div
          :if={length(@traffic.routes) > 1}
          id="traffic-routes"
          class="rounded-lg bg-base-100 border border-base-content/5 overflow-hidden"
        >
          <div class="px-4 py-3 border-b border-base-content/5">
            <h3 class="text-sm font-semibold text-base-content">Routes</h3>
            <p class="text-[11px] text-base-content/40 mt-0.5">
              Lifetime totals per Traefik router
            </p>
          </div>
          <div class="divide-y divide-base-content/5">
            <div
              :for={route <- @traffic.routes}
              class="flex items-center gap-4 px-4 py-3 hover:bg-base-200/30 transition-colors duration-150"
            >
              <div class="min-w-0 flex-1">
                <p class="text-sm font-medium text-base-content truncate">
                  {route.host}<span class="text-base-content/40">{route.path}</span>
                </p>
                <p class="text-[11px] text-base-content/30 truncate font-mono">
                  {route.subject || route.name}
                </p>
              </div>
              <span class={[
                "shrink-0 rounded px-1.5 py-0.5 text-[10px] font-medium uppercase tracking-wider",
                route_kind_class(route.kind)
              ]}>
                {route_kind_label(route.kind)}
              </span>
              <div class="w-20 shrink-0 text-right">
                <p class="text-sm font-semibold text-base-content tabular-nums">
                  {format_traffic_number(route.stats.requests_total)}
                </p>
                <p class="text-[10px] text-base-content/30 uppercase tracking-wider">reqs</p>
              </div>
              <div class="w-20 shrink-0 text-right">
                <p class={[
                  "text-sm font-semibold tabular-nums",
                  if(route.stats.error_count > 0,
                    do: "text-error",
                    else: "text-base-content/40"
                  )
                ]}>
                  {format_traffic_number(route.stats.error_count)}
                </p>
                <p class="text-[10px] text-base-content/30 uppercase tracking-wider">errors</p>
              </div>
              <div class="w-24 shrink-0 text-right hidden sm:block">
                <p class="text-sm font-semibold text-base-content tabular-nums">
                  {format_bytes(route.stats.responses_bytes_total)}
                </p>
                <p class="text-[10px] text-base-content/30 uppercase tracking-wider">out</p>
              </div>
            </div>
          </div>
        </div>
      <% else %>
        <div
          id="traffic-unavailable"
          class="rounded-lg bg-base-100 border border-base-content/5 overflow-hidden"
        >
          <div class="px-4 py-3 border-b border-base-content/5">
            <h3 class="text-sm font-semibold text-base-content">Traffic</h3>
          </div>
          <div class="py-8 text-center">
            <.icon name="hero-globe-alt" class="size-8 text-base-content/15 mx-auto mb-3" />
            <p class="text-sm text-base-content/50">
              {no_traffic_reason(@deployment)}
            </p>
            <p class="text-xs text-base-content/30 mt-1">
              Traffic metrics require a domain and reverse proxy routing.
            </p>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  defp format_traffic_number(n) when is_number(n) and n >= 1_000_000,
    do: "#{Float.round(n / 1_000_000, 1)}M"

  defp format_traffic_number(n) when is_number(n) and n >= 1_000,
    do: "#{Float.round(n / 1_000, 1)}K"

  # Window totals are diffs of float-valued samples, so this arrives as 43.0 rather
  # than 43. A request count is a whole number either way.
  defp format_traffic_number(n) when is_number(n), do: to_string(round(n))
  defp format_traffic_number(_), do: "0"

  defp format_rate(rpm) when is_number(rpm) and rpm >= 1,
    do: "#{Float.round(rpm, 1)}/min"

  defp format_rate(rpm) when is_number(rpm) and rpm > 0,
    do: "#{Float.round(rpm * 60, 1)}/hr"

  defp format_rate(_), do: "idle"

  # The chart axis is already labelled "per minute", so the number carries no unit.
  defp format_chart_rate(value) when is_number(value) and value >= 100,
    do: format_traffic_number(value)

  defp format_chart_rate(value) when is_number(value), do: "#{Float.round(value * 1.0, 1)}"
  defp format_chart_rate(_), do: "—"

  defp format_percent_1(value) when is_number(value), do: "#{Float.round(value * 1.0, 1)}%"
  defp format_percent_1(_), do: "—"

  defp format_latency(ms) when is_number(ms) and ms >= 1_000,
    do: "#{Float.round(ms / 1_000, 2)} s"

  defp format_latency(ms) when is_number(ms) and ms >= 1, do: "#{round(ms)} ms"
  defp format_latency(ms) when is_number(ms) and ms > 0, do: "<1 ms"
  defp format_latency(_), do: "—"

  # Codes sort as numbers, not as strings -- otherwise "1000" would land between
  # "100" and "200", and the bar's colour bands would interleave.
  defp status_segments(stats) do
    stats.status_breakdown
    |> Enum.sort_by(fn {code, _} ->
      case Integer.parse(to_string(code)) do
        {n, _} -> n
        :error -> 999_999
      end
    end)
  end

  # Traefik records `code="0"` for a connection that never produced an HTTP status --
  # in practice a websocket that was upgraded and held open. Labelling it "0" reads
  # like a bug; labelling it as what it is does not.
  defp status_label("0"), do: "upgraded"
  defp status_label(code), do: to_string(code)

  defp status_code_fill("0"), do: "bg-base-content/25"

  defp status_code_fill(code) when is_binary(code) do
    cond do
      String.starts_with?(code, "2") -> "bg-success"
      String.starts_with?(code, "3") -> "bg-info"
      String.starts_with?(code, "4") -> "bg-warning"
      String.starts_with?(code, "5") -> "bg-error"
      true -> "bg-base-content/25"
    end
  end

  defp status_code_fill(_), do: "bg-base-content/25"

  defp segment_width(_count, total) when not is_number(total) or total <= 0, do: 0

  # A slice that rounds to zero width vanishes from the bar entirely, so a handful of
  # 500s among a million 200s would look like a clean record. Floored at a hairline.
  defp segment_width(count, total) do
    max(Float.round(count / total * 100, 2), 0.4)
  end

  # `{label, count, share-of-measured-requests}` per latency band, for the bars.
  defp latency_bands(stats) do
    bands = TraefikMetrics.latency_histogram(stats)
    total = bands |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    if total > 0 do
      Enum.map(bands, fn {label, count} ->
        {label, count, Float.round(count / total * 100, 2)}
      end)
    else
      []
    end
  end

  defp sorted_breakdown(breakdown) do
    Enum.sort_by(breakdown, fn {_key, count} -> -count end)
  end

  defp route_kind_label(:primary), do: "host"
  defp route_kind_label(:host), do: "alias"
  defp route_kind_label(:path), do: "path"
  defp route_kind_label(_), do: "route"

  defp route_kind_class(:primary), do: "bg-primary/10 text-primary"
  defp route_kind_class(:host), do: "bg-info/10 text-info"
  defp route_kind_class(:path), do: "bg-base-200 text-base-content/50"
  defp route_kind_class(_), do: "bg-base-200 text-base-content/50"

  defp traffic_coverage_label(%{covered_seconds: 0}), do: "Waiting for the first samples"

  defp traffic_coverage_label(traffic) do
    window_seconds = traffic.window_minutes * 60

    # A window the samples do not fill -- a fresh boot, or a gap while the collector was
    # down -- would otherwise read as a quiet period rather than as missing data.
    if traffic.covered_seconds < window_seconds * 0.8 do
      "Last #{humanize_minutes(traffic.window_minutes)} · #{humanize_seconds(traffic.covered_seconds)} of samples"
    else
      "Last #{humanize_minutes(traffic.window_minutes)}"
    end
  end

  defp humanize_minutes(minutes) when minutes >= 1440, do: "#{div(minutes, 1440)}d"
  defp humanize_minutes(minutes) when minutes >= 60, do: "#{div(minutes, 60)}h"
  defp humanize_minutes(minutes), do: "#{minutes}m"

  defp humanize_seconds(seconds) when seconds >= 3600, do: "#{round(seconds / 3600)}h"
  defp humanize_seconds(seconds) when seconds >= 60, do: "#{round(seconds / 60)}m"
  defp humanize_seconds(seconds), do: "#{round(seconds)}s"

  defp no_traffic_reason(%{domain: domain}) when domain in [nil, ""],
    do: "No domain configured for this deployment."

  defp no_traffic_reason(deployment) do
    "This deployment is not routed through the proxy " <>
      "(#{Access.effective_exposure(deployment)} access), so Traefik never sees its requests."
  end
end
