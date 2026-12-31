defmodule HomelabWeb.DeploymentLive.BackupsTab do
  @moduledoc """
  The Backups tab of a deployment: its schedule and when it was last backed up, the
  control that starts a backup now, the schedule's controls, and the history of its
  backup runs with each failure's reason.
  """
  use HomelabWeb, :html

  import HomelabWeb.BackupComponents
  import HomelabWeb.DeploymentLive.Components, only: [format_bytes: 1]
  import HomelabWeb.LocalTime

  alias Homelab.Backups
  alias Homelab.Backups.Coverage

  attr :admin?, :boolean, required: true, doc: "whether the viewer may start a backup"

  attr :jobs, :list,
    required: true,
    doc: "the deployment's backup runs, newest first, as the page keeps them current"

  attr :schedule, :any,
    required: true,
    doc: "the deployment's `BackupSchedule`, or nil when none was ever set"

  attr :schedule_form, Phoenix.HTML.Form, required: true

  attr :keep, :map,
    required: true,
    doc: "the retention counts in force, `%{daily: n, weekly: n}`"

  def tab(assigns) do
    assigns =
      assign(assigns,
        last_backup_at: Backups.last_restorable_at(assigns.jobs),
        ended?: Enum.any?(assigns.jobs, &(&1.status in [:completed, :failed])),
        in_flight: in_flight(assigns.jobs, DateTime.utc_now()),
        scheduled?: match?(%{enabled: true}, assigns.schedule)
      )

    ~H"""
    <div id="backups-tab" class="space-y-8">
      <.page_header id="backups-header" title="Backups">
        <:fact>
          <span :if={@scheduled?} id="backups-schedule">
            Daily at
            <.local_time
              id="backups-schedule-time"
              at={@schedule.next_run_at}
              format="time"
            />
          </span>
          <span :if={!@scheduled?} id="backups-schedule">Scheduled backups off</span>
        </:fact>
        <:fact :if={@last_backup_at}>
          <span id="backups-last">
            Last backup <.local_time id="backups-last-at" at={@last_backup_at} format="short" />
          </span>
        </:fact>
        <:fact :if={!@last_backup_at and @ended?}>
          <.state id="backups-never-succeeded" tone="error">
            {if Enum.any?(@jobs, &Coverage.lost?/1),
              do: "None can be restored",
              else: "Never succeeded"}
          </.state>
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

      <.form
        :if={@admin?}
        for={@schedule_form}
        id="backup-schedule-form"
        phx-submit="save_backup_schedule"
      >
        <.settings_group id="backups-schedule-settings" title="Schedule">
          <.setting_row
            id="backup-schedule-enabled-row"
            label="Back up daily"
            help="Backs this app up every day at the time below."
          >
            <.input
              type="checkbox"
              field={@schedule_form[:enabled]}
              id="backup-schedule-enabled"
              aria-label="Back up daily"
            />
          </.setting_row>
          <.setting_row
            id="backup-schedule-time-row"
            label="Time"
            help="In your browser's time zone. A day missed while HIAB was down runs once when it is back."
          >
            <div class="hl-row justify-end">
              <.utc_time_input
                id="backup-schedule-time"
                field={@schedule_form[:time_utc]}
                label="Time"
              />
              <button id="backup-schedule-save" type="submit" class="hl-btn hl-btn-primary">
                Save
              </button>
            </div>
          </.setting_row>
          <.setting_row
            id="backup-schedule-retention-row"
            label="Retention"
            help="Applies to scheduled backups while the schedule is on. Backups made with Back up now are kept until deleted."
          >
            <span id="backup-schedule-retention">
              Newest of each of the last {@keep.daily} {days(@keep.daily)} and {@keep.weekly} {weeks(
                @keep.weekly
              )}
            </span>
            <:note>
              <.link navigate={~p"/settings?section=backups"}>Change in Settings › Backups</.link>
            </:note>
          </.setting_row>
        </.settings_group>
      </.form>

      <section :if={@jobs != []} id="backups-history" aria-labelledby="backups-history-heading">
        <.section_heading id="backups-history-heading" title="History">
          <:actions>
            <span class="hl-subtle">{length(@jobs)} {runs(length(@jobs))}</span>
          </:actions>
        </.section_heading>
        <.table_well id="backups-table" rows={@jobs} row_id={&"backup-job-#{&1.id}"}>
          <:col :let={job} label="Started">
            <.local_time id={"backup-job-#{job.id}-started"} at={started_at(job)} format="short" />
          </:col>
          <:col :let={job} label="Result">
            <% {tone, word} = result(job.status) %>
            <.pill tone={tone}>{word}</.pill>
            <p :if={job.status == :pending} class="hl-subtle mt-1">
              Queued for
              <.local_time
                id={"backup-job-#{job.id}-due"}
                at={job.scheduled_at}
                format="short"
              />
            </p>
            <.failure_detail
              :if={job.status == :failed}
              id={"backup-job-#{job.id}-failure"}
              message={job.error_message}
            />
            <.archive_state id={"backup-job-#{job.id}-archive"} backup={job} />
            <.restore_state id={"backup-job-#{job.id}-restore"} restores={job.restores} />
            <p :if={job.prune_blocked} id={"backup-job-#{job.id}-kept"} class="hl-subtle mt-1">
              Retention can't delete this backup: {job.prune_blocked}
            </p>
          </:col>
          <:col :let={job} label="Trigger">
            <span id={"backup-job-#{job.id}-trigger"}>{trigger(job.trigger)}</span>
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

  defp trigger(:scheduled), do: "Schedule"
  defp trigger(:manual), do: "Back up now"

  defp runs(1), do: "run"
  defp runs(_count), do: "runs"

  defp days(1), do: "day"
  defp days(_count), do: "days"

  defp weeks(1), do: "week"
  defp weeks(_count), do: "weeks"

  # HIAB does not know when a backup it only found at the destination was started.
  defp started_at(%{status: :completed, started_at: nil} = job), do: job.completed_at
  defp started_at(job), do: job.started_at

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
