defmodule HomelabWeb.DeploymentLive.LogsTab do
  @moduledoc """
  The Logs tab of a deployment: the container's recent output, with stderr marked,
  and the follow and refresh controls.
  """
  use HomelabWeb, :html

  # How many of the newest lines one fetch asks the orchestrator for. The summary tells
  # "the last N" (more may exist) from "all of them" (fewer came back) by comparing to it.
  @tail_lines 200

  @doc "How many of the newest lines one fetch asks the orchestrator for."
  def tail_lines, do: @tail_lines

  attr :follow_logs, :boolean, required: true
  attr :logs_loading, :boolean, required: true
  attr :logs_error, :string, required: true
  attr :logs_notice, :string, required: true
  attr :log_lines, :list, required: true

  def tab(assigns) do
    ~H"""
    <div id="logs-tab" class="flex flex-col gap-6">
      <.page_header id="logs-header" title="Logs" />

      <.notice :if={@logs_error} id="logs-error" tone="error" title="Failed to load logs">
        {if @log_lines == [],
          do: "Refresh to try again.",
          else: "The lines below are from the last successful fetch."}
        <:details>{@logs_error}</:details>
      </.notice>

      <%= if @logs_notice do %>
        <.empty_state id="logs-notice" icon="hero-cube" title="No container">
          <span class="whitespace-pre-wrap">{@logs_notice}</span>
          <.link id="logs-refresh" phx-click="refresh_logs">Refresh</.link>
        </.empty_state>
      <% else %>
        <.log_view
          id="logs"
          summary={summary(@log_lines, @logs_loading, @logs_error)}
          lines={@log_lines}
          follow={@follow_logs}
          on_follow="toggle_follow_logs"
          on_refresh="refresh_logs"
          refreshing={@logs_loading}
        />
      <% end %>
    </div>
    """
  end

  defp summary([], true, _error), do: "Loading logs…"
  defp summary([], false, error) when is_binary(error), do: "No lines loaded"
  defp summary([], false, nil), do: "No output"

  defp summary(lines, _loading, _error) do
    case length(lines) do
      count when count >= @tail_lines -> "Last #{@tail_lines} lines · stdout and stderr"
      1 -> "All 1 line · stdout and stderr"
      count -> "All #{count} lines · stdout and stderr"
    end
  end
end
