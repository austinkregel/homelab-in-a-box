defmodule HomelabWeb.DeploymentLive.LogsTab do
  @moduledoc """
  The Logs tab of a deployment: the container's recent output, with stderr marked,
  and the follow and refresh controls.
  """
  use HomelabWeb, :html

  attr :follow_logs, :boolean, required: true
  attr :logs_loading, :boolean, required: true
  attr :logs_error, :string, required: true
  attr :logs_notice, :string, required: true
  attr :log_lines, :list, required: true

  def tab(assigns) do
    ~H"""
    <div id="logs-tab" class="rounded-lg bg-base-100 border border-base-content/5 overflow-hidden">
      <div class="flex items-center justify-between px-4 py-3 border-b border-base-content/5 bg-base-200/50">
        <div class="flex items-center gap-4">
          <label class="flex items-center gap-2 text-sm cursor-pointer">
            <input
              id="logs-follow"
              type="checkbox"
              phx-click="toggle_follow_logs"
              checked={@follow_logs}
              class="rounded border-base-content/20"
            />
            <span class="text-base-content/70">Follow</span>
          </label>
          <button
            id="logs-refresh"
            type="button"
            phx-click="refresh_logs"
            disabled={@logs_loading}
            class="text-sm text-primary hover:text-primary/80 disabled:opacity-50"
          >
            Refresh
          </button>
        </div>
      </div>
      <div
        id="log-viewer"
        phx-hook=".LogViewer"
        class="h-[400px] overflow-auto bg-base-300 p-4"
      >
        <pre :if={@logs_loading} class="text-sm text-base-content/50 font-mono">
              Loading logs...
            </pre>
        <div :if={!@logs_loading} class="text-sm text-base-content font-mono">
          <div :if={@logs_error} id="logs-error" role="alert" class="mb-3 text-error">
            <p>Failed to load logs: {@logs_error}</p>
            <p :if={@log_lines != []}>
              The lines below are from the last successful fetch.
            </p>
          </div>
          <p :if={@logs_notice} id="logs-notice" class="whitespace-pre-wrap">{@logs_notice}</p>
          <div id="log-lines">
            <div
              :for={line <- @log_lines}
              data-stream={line.stream}
              class={[
                "flex gap-2",
                line.stream == :stderr && "border-l-2 border-error bg-error/10 pl-2"
              ]}
            >
              <span :if={line.stream == :stderr} class="shrink-0 select-none text-error">
                stderr
              </span>
              <span class="min-w-0 whitespace-pre-wrap break-all">{line.text}</span>
            </div>
          </div>
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".LogViewer">
        export default {
          updated() {
            this.el.scrollTop = this.el.scrollHeight
          }
        }
      </script>
    </div>
    """
  end
end
