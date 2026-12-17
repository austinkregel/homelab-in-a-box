defmodule HomelabWeb.DeploymentLive.BackupsTab do
  @moduledoc """
  The Backups tab of a deployment: when it was last backed up, the control that starts a
  backup now, and the history of its backup runs with each failure's reason.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components, only: [format_bytes: 1]

  alias Homelab.Backups.Failure

  attr :admin?, :boolean, required: true, doc: "whether the viewer may start a backup"

  attr :jobs, :list,
    required: true,
    doc: "the deployment's backup runs, newest first, as the page keeps them current"

  def tab(assigns) do
    assigns =
      assign(assigns,
        last_backup_at: last_backup_at(assigns.jobs),
        in_flight: in_flight(assigns.jobs, DateTime.utc_now())
      )

    ~H"""
    <div id="backups-tab" class="space-y-8">
      <.page_header id="backups-header" title="Backups">
        <:fact :if={@last_backup_at}>
          <span id="backups-last">Last backup {format_time(@last_backup_at)}</span>
        </:fact>
        <:actions :if={@admin?}>
          <%!-- The label is the state of the run, read from the job rather than from the
                click: a click only queues one. How it ended is the History row's to say. --%>
          <button
            id="backup-now"
            type="button"
            phx-click="trigger_backup"
            disabled={@in_flight != nil}
            class="hl-btn hl-btn-secondary"
          >
            <%= case @in_flight do %>
              <% :running -> %>
                <.icon name="hero-arrow-path" class="hl-icon size-4 animate-spin" />Backing up…
              <% :queued -> %>
                <.icon name="hero-clock" class="hl-icon size-4" />Backup queued
              <% nil -> %>
                Back up now
            <% end %>
          </button>
        </:actions>
      </.page_header>

      <section :if={@jobs != []} id="backups-history" aria-labelledby="backups-history-heading">
        <.section_heading id="backups-history-heading" title="History">
          <:actions>
            <span class="hl-subtle">{length(@jobs)} {runs(length(@jobs))}</span>
          </:actions>
        </.section_heading>
        <.table_well id="backups-table" rows={@jobs} row_id={&"backup-job-#{&1.id}"}>
          <:col :let={job} label="Started">{format_time(job.started_at)}</:col>
          <:col :let={job} label="Result">
            <% {tone, word} = result(job.status) %>
            <.pill tone={tone}>{word}</.pill>
            <p :if={job.status == :pending} class="hl-subtle mt-1">
              Queued for {format_time(job.scheduled_at)}
            </p>
            <.failure :if={job.status == :failed} id={"backup-job-#{job.id}-failure"} job={job} />
          </:col>
          <:col :let={job} label="Size" num>{format_bytes(job.size_bytes)}</:col>
          <:col :let={job} label="Took" num>{took(job)}</:col>
        </.table_well>
      </section>

      <.empty_state
        :if={@jobs == []}
        id="backups-empty"
        icon="hero-archive-box"
        title="No backups yet"
      >
        Back up now archives this app's data to the backup destination.
      </.empty_state>
    </div>
    """
  end

  # The reason a run failed, as `Backups.execute_backup/1` stored it: the condition, the
  # next action when there is one, and the original term behind Details.
  attr :id, :string, required: true
  attr :job, :map, required: true

  defp failure(assigns) do
    assigns = assign(assigns, :failure, Failure.from_message(assigns.job.error_message))

    ~H"""
    <div id={@id} class="mt-1 max-w-md space-y-1 text-xs leading-4">
      <p class="hl-ink-error">{@failure.summary}</p>
      <p :if={@failure.fix} class="hl-subtle">{@failure.fix}</p>
      <details :if={@failure.detail != ""}>
        <summary class="hl-subtle cursor-pointer">Details</summary>
        <code class="hl-mono break-all">{@failure.detail}</code>
      </details>
    </div>
    """
  end

  defp last_backup_at(jobs) do
    jobs
    |> Enum.filter(&(&1.status == :completed and &1.completed_at))
    |> Enum.map(& &1.completed_at)
    |> Enum.max(DateTime, fn -> nil end)
  end

  # Whether a run is under way: `:running` once the scheduler has started one, `:queued`
  # while one is due and waiting to be picked up. A run scheduled for later is neither;
  # its History row says when it is due.
  defp in_flight(jobs, now) do
    cond do
      Enum.any?(jobs, &(&1.status == :running)) ->
        :running

      Enum.any?(jobs, &(&1.status == :pending and DateTime.compare(&1.scheduled_at, now) != :gt)) ->
        :queued

      true ->
        nil
    end
  end

  defp result(:completed), do: {"success", "Completed"}
  defp result(:failed), do: {"error", "Failed"}
  defp result(:running), do: {"info", "In progress"}
  defp result(:pending), do: {"warning", "Pending"}

  defp runs(1), do: "run"
  defp runs(_count), do: "runs"

  defp format_time(nil), do: "—"
  defp format_time(datetime), do: Calendar.strftime(datetime, "%b %-d, %H:%M")

  # How long a finished run took, from when it started to when it settled.
  defp took(%{started_at: %DateTime{} = started, completed_at: %DateTime{} = completed}),
    do: format_duration(DateTime.diff(completed, started))

  defp took(_job), do: "—"

  defp format_duration(seconds) when seconds < 60, do: "#{seconds} s"
  defp format_duration(seconds) when seconds < 3600, do: "#{div(seconds, 60)} min"

  defp format_duration(seconds) do
    case rem(seconds, 3600) |> div(60) do
      0 -> "#{div(seconds, 3600)} h"
      minutes -> "#{div(seconds, 3600)} h #{minutes} min"
    end
  end
end
