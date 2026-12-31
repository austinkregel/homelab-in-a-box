defmodule HomelabWeb.SettingsLive.HomelabData do
  @moduledoc """
  The Homelab data group of Settings › Backups: HIAB's own database and secrets, whether
  they are backed up, and when (`Homelab.Backups.Instance`).
  """
  use HomelabWeb, :html

  import HomelabWeb.BackupComponents, only: [failure_detail: 1]
  import HomelabWeb.DeploymentLive.Components, only: [format_bytes: 1]
  import HomelabWeb.LocalTime

  alias Homelab.Backups.Instance
  alias Homelab.Backups.Instance.Database
  alias Homelab.Backups.TargetConfig
  alias Homelab.Backups.Targets.{LocalDisk, S3}
  alias Homelab.Bootstrap

  @doc "What the group shows, read now."
  def load do
    now = DateTime.utc_now()
    schedule = Instance.schedule()
    {:ok, server} = Database.server()

    %{
      database: database_name(),
      database_bytes: server.size_bytes,
      secrets: secrets_name(),
      secrets_bytes: byte_size(Instance.secret_key_base()),
      enabled?: schedule.enabled,
      time_of_day: Calendar.strftime(schedule.time_of_day, "%H:%M"),
      next_run_at: Instance.next_run_at(schedule, now),
      protection: Instance.protection(now),
      last_completed: Instance.last_completed(),
      failed: Instance.last_failure(),
      in_flight: Instance.in_flight(),
      ready: Instance.ready(),
      destination: destination(),
      folder?: match?({:ok, LocalDisk, _config}, TargetConfig.resolve())
    }
  end

  defp database_name do
    if Bootstrap.provisions_database?() do
      Bootstrap.postgres_volume()
    else
      %{host: host, database: database} = Database.connection()
      "#{host}/#{database}"
    end
  end

  # Set in the environment, the key is not in the volume.
  defp secrets_name do
    if System.get_env("SECRET_KEY_BASE"),
      do: "SECRET_KEY_BASE",
      else: Bootstrap.secrets_volume()
  end

  defp destination do
    case TargetConfig.resolve() do
      {:ok, LocalDisk, %{root: root}} -> root
      {:ok, S3, %{bucket: bucket, endpoint: endpoint}} -> "#{bucket} at #{endpoint}"
      {:error, _} -> nil
    end
  end

  attr :data, :map, required: true, doc: "what `load/0` returned"
  attr :enabled?, :boolean, required: true, doc: "the schedule's switch as the form shows it"
  attr :time_of_day, :string, required: true, doc: "its UTC time as the form shows it"

  def group(assigns) do
    {tone, word} = standing(assigns.data.protection)

    assigns =
      assign(assigns, tone: tone, word: word, shortcoming: shortcoming(assigns.data.protection))

    ~H"""
    <.settings_group
      id="homelab-data"
      title="Homelab data"
      description="Every space, app, setting and stored password in HIAB. What the apps keep is in their own backups, and the metric history behind the charts is not backed up."
    >
      <.setting_row
        id="homelab-data-database"
        label={@data.database}
        mono
        help={"Database · #{format_bytes(@data.database_bytes)}"}
      >
        <.pill tone={@tone}>{@word}</.pill>
      </.setting_row>
      <.setting_row
        id="homelab-data-secrets"
        label={@data.secrets}
        mono
        help={"Secrets · #{format_bytes(@data.secrets_bytes)}"}
      >
        <.pill tone={@tone}>{@word}</.pill>
      </.setting_row>

      <.setting_row
        id="homelab-data-schedule"
        label="Schedule"
        help="Every day at this time in your browser's time zone. A day missed while HIAB was down runs once when it is back."
      >
        <div class="hl-row justify-end">
          <.utc_time_input
            id="homelab-data-time"
            field={to_form(%{"time_of_day" => @time_of_day}, as: :instance_backup)[:time_of_day]}
            label="Time"
          />
          <.form_switch
            id="homelab-data-enabled"
            name="instance_backup[enabled]"
            checked={@enabled?}
            label="Back up daily"
          />
        </div>
      </.setting_row>

      <.setting_row id="homelab-data-last" label="Last backup">
        <.local_time
          :if={@data.last_completed}
          id="homelab-data-last-at"
          at={@data.last_completed.completed_at}
          format="short"
        />
        <span :if={is_nil(@data.last_completed)}>None yet</span>
        <:note :if={@shortcoming}>
          <span id="homelab-data-shortcoming">{@shortcoming}</span>
        </:note>
        <:note :if={@data.folder?}>
          <span id="homelab-data-folder">
            The destination is a folder. If its disk is in this machine, the backups are lost
            with the machine.
          </span>
        </:note>
        <:note :if={@data.failed}>
          Failed
          <.local_time id="homelab-data-failed-at" at={@data.failed.completed_at} format="short" />
          <.failure_detail id="homelab-data-failure" message={@data.failed.error_message} />
        </:note>
      </.setting_row>

      <.setting_row id="homelab-data-next" label="Next backup">
        <.local_time
          :if={@data.next_run_at}
          id="homelab-data-next-at"
          at={@data.next_run_at}
          format="short"
        />
        <span :if={is_nil(@data.next_run_at)}>None scheduled</span>
      </.setting_row>

      <.setting_row id="homelab-data-now" label="Back up now" help={run_help(@data)}>
        <button
          id="back-up-hiab"
          type="button"
          phx-click="back_up_hiab"
          disabled={@data.ready != :ok or @data.in_flight != nil}
          class="hl-btn hl-btn-sm hl-btn-secondary"
        >
          <%= case @data.in_flight do %>
            <% :running -> %>
              <.icon name="hero-arrow-path" class="hl-icon size-4 animate-spin" />Backing up…
            <% :pending -> %>
              <.icon name="hero-clock" class="hl-icon size-4" />Backup queued
            <% nil -> %>
              Back up now
          <% end %>
        </button>
      </.setting_row>
    </.settings_group>
    """
  end

  @standings %{
    protected: {"success", "Protected"},
    no_target_configured: {"warning", "No destination"},
    destination_incomplete: {"error", "Destination not usable"},
    recovery_key_not_stored: {"warning", "Recovery key not stored"},
    recovery_key_confirm_again: {"warning", "Confirm the recovery key"},
    recovery_key_missing: {"error", "Recovery key missing"},
    recovery_key_unreadable: {"error", "Recovery key unreadable"},
    last_run_failed: {"error", "Last backup failed"},
    never_completed: {"warning", "Not backed up yet"},
    elsewhere: {"warning", "Backup is elsewhere"},
    archive_missing: {"error", "Backup is gone"},
    archive_damaged: {"error", "Backup is damaged"},
    manifest_missing: {"error", "Backup is incomplete"},
    unchecked: {"warning", "Could not be checked"},
    under_another_key: {"warning", "Needs another key"},
    too_old: {"error", "Backup is too old"},
    schedule_off: {"warning", "Schedule off"}
  }

  # Whether there is a backup to restore from and another one coming, or what is in the way.
  defp standing({:unprotected, reason}), do: standing(reason)
  defp standing({reason, _detail}), do: standing(reason)
  defp standing(reason), do: Map.fetch!(@standings, reason)

  # What is wrong with the last backup, where the pill alone does not say.
  defp shortcoming({:unprotected, {:elsewhere, place}}),
    do: "It is at #{place}, which is not the destination now."

  defp shortcoming({:unprotected, :archive_missing}),
    do: "It is not at the destination any more."

  defp shortcoming({:unprotected, :archive_damaged}),
    do: "It is not the size it was written with, so a part of it is gone."

  defp shortcoming({:unprotected, :manifest_missing}),
    do: "The file that opens it is gone from the destination, and could not be written again."

  defp shortcoming({:unprotected, :unchecked}),
    do: "HIAB could not look at the destination to see whether it is still there."

  defp shortcoming({:unprotected, :under_another_key}),
    do: "It was made under another recovery key than the one you confirmed."

  defp shortcoming({:unprotected, :too_old}),
    do: "It is more than 48 hours old, and there should be one every day."

  defp shortcoming(_protection), do: nil

  defp run_help(%{ready: {:error, :no_target_configured}}),
    do: "Needs a destination, and the recovery key stored off this machine."

  defp run_help(%{ready: {:error, :recovery_key_not_stored}}),
    do: "Needs the recovery key stored off this machine, or nothing could read the backup."

  defp run_help(%{ready: {:error, :recovery_key_confirm_again}}),
    do: "Needs the recovery key confirmed once more. See Recovery key above."

  defp run_help(%{ready: {:error, _missing_or_unreadable}}),
    do: "Needs the recovery key, which is missing or cannot be read."

  defp run_help(%{destination: nil}), do: "The destination above is not complete."
  defp run_help(%{destination: place}), do: "Writes the database and secrets to #{place}."
end
