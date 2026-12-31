defmodule HomelabWeb.SettingsLive.BackupsSection do
  @moduledoc """
  The Backups section of Settings: where archives are written, how many scheduled
  backups retention keeps, and the recovery key every backup is encrypted under.
  """
  use HomelabWeb, :html

  alias HomelabWeb.SettingsLive.HomelabData

  attr :backup_target_status, :any, required: true
  attr :backup_target_form, :map, required: true
  attr :backup_target_kind, :string, required: true
  attr :recovery_key_fingerprint, :string, required: true
  attr :recovery_key_problem, :string, required: true, doc: "why a key there was is no use now"

  attr :recovery_key_confirmation, :atom,
    required: true,
    values: [:confirmed, :again, :none],
    doc: "whether the key is confirmed as stored; `:again` is a confirmation of some key"

  attr :revealed_recovery_key, :string, required: true
  attr :keep_daily, :string, required: true, doc: "the daily count as the form shows it"
  attr :keep_weekly, :string, required: true, doc: "the weekly count as the form shows it"

  attr :homelab_data, :map, required: true, doc: "what `HomelabData.load/0` returned"
  attr :instance_backup_enabled?, :boolean, required: true, doc: "as the form shows it"
  attr :instance_backup_time, :string, required: true, doc: "as the form shows it, in UTC"

  def section(assigns) do
    ~H"""
    <div>
      <.form
        for={@backup_target_form}
        id="settings-form"
        phx-change="settings_change"
        phx-submit="save_settings"
        class="hl-settings"
      >
        <.settings_group id="backups-destination" title="Destination">
          <.setting_row
            id="backup-kind-row"
            label="Destination"
            help="A local disk protects a volume; object storage is what survives losing this machine."
          >
            <div class="hl-row justify-end" role="group" aria-label="Destination">
              <button
                :for={{value, label} <- [{"local_disk", "Local disk"}, {"s3", "S3-compatible"}]}
                type="button"
                id={"backup-kind-#{value}"}
                phx-click="select_backup_target_kind"
                phx-value-kind={value}
                aria-pressed={to_string(@backup_target_kind == value)}
                class={[
                  "hl-btn hl-btn-sm hl-btn-secondary",
                  @backup_target_kind == value && "hl-primary"
                ]}
              >
                {label}
              </button>
            </div>
            <:note>
              <%= case @backup_target_status do %>
                <% {:ok, module, _} -> %>
                  <.state id="backup-target-status" tone="success">
                    Backups are written to {module.display_name()}
                  </.state>
                <% {:error, {:backup_root_not_mounted, _root}} -> %>
                  <.state id="backup-target-status" tone="error">
                    Not mounted into HIAB's container
                  </.state>
                <% {:error, {:backup_disk_missing, _root}} -> %>
                  <.state id="backup-target-status" tone="error">
                    HIAB's backups are not in this folder. Its disk may not be mounted.
                  </.state>
                  <button
                    type="button"
                    id="use-backup-folder"
                    phx-click="use_backup_folder"
                    data-confirm="Write backups to this folder from now on? The ones made before are not in it."
                    class="hl-btn hl-btn-sm hl-btn-secondary mt-2"
                  >
                    Use this folder
                  </button>
                <% {:error, _} -> %>
                  <.state id="backup-target-status" tone="warning">Not configured</.state>
              <% end %>
            </:note>
          </.setting_row>

          <input type="hidden" name="target[kind]" value={@backup_target_kind} />

          <.setting_row
            :if={@backup_target_kind == "local_disk"}
            id="backup-root-row"
            label="Backup root"
            help="An absolute host path, mounted into the container at the same path."
          >
            <.target_input
              field={@backup_target_form[:root]}
              label="Backup root"
              placeholder="/srv/homelab/backups"
            />
          </.setting_row>

          <%= if @backup_target_kind == "s3" do %>
            <.setting_row id="backup-s3-endpoint-row" label="Endpoint">
              <.target_input
                field={@backup_target_form[:s3_endpoint]}
                label="Endpoint"
                placeholder="https://s3.us-west-002.backblazeb2.com"
              />
            </.setting_row>
            <.setting_row id="backup-s3-bucket-row" label="Bucket">
              <.target_input field={@backup_target_form[:s3_bucket]} label="Bucket" />
            </.setting_row>
            <.setting_row id="backup-s3-region-row" label="Region">
              <.target_input
                field={@backup_target_form[:s3_region]}
                label="Region"
                placeholder="us-east-1"
              />
            </.setting_row>
            <.setting_row id="backup-s3-prefix-row" label="Prefix">
              <.target_input
                field={@backup_target_form[:s3_prefix]}
                label="Prefix"
                placeholder="homelab"
              />
            </.setting_row>
            <.setting_row id="backup-s3-access-key-row" label="Access key">
              <.target_input field={@backup_target_form[:s3_access_key_id]} label="Access key" />
            </.setting_row>
            <.setting_row id="backup-s3-secret-key-row" label="Secret key">
              <input
                type="password"
                id={@backup_target_form[:s3_secret_access_key].id}
                name={@backup_target_form[:s3_secret_access_key].name}
                value=""
                placeholder="unchanged"
                autocomplete="off"
                aria-label="Secret key"
                phx-update="ignore"
                class="hl-input hl-mono"
              />
            </.setting_row>
            <.setting_row
              id="backup-s3-storage-class-row"
              label="Storage class"
              help="For the backups of apps. One in GLACIER or DEEP_ARCHIVE costs less to keep, and has to be thawed at the provider before it can be restored. HIAB's own backup never goes in these."
            >
              <.target_input
                field={@backup_target_form[:s3_storage_class]}
                label="Storage class"
                placeholder="STANDARD"
              />
            </.setting_row>
          <% end %>

          <.setting_row
            id="backup-compression-row"
            label="Compression"
            help="Already-compressed libraries (FLAC, MP4) will not shrink, so gzip costs CPU for nothing on those."
          >
            <select
              id={@backup_target_form[:compression].id}
              name={@backup_target_form[:compression].name}
              aria-label="Compression"
              class="hl-input"
            >
              {Phoenix.HTML.Form.options_for_select(
                [{"gzip", "gzip"}, {"None", "none"}],
                @backup_target_form[:compression].value
              )}
            </select>
          </.setting_row>
        </.settings_group>

        <.settings_group
          id="backups-retention"
          title="Retention"
          description="After each scheduled backup, HIAB and every app with its schedule on keep these and delete their older scheduled backups. Backups made with Back up now are kept until deleted."
        >
          <.setting_row
            id="backup-keep-daily-row"
            label="Daily backups kept"
            help="Keeps the newest scheduled backup from each of the latest this many days (UTC) that have one."
          >
            <input
              type="number"
              min="1"
              step="1"
              id="retention-keep-daily"
              name="retention[keep_daily]"
              value={@keep_daily}
              aria-label="Daily backups kept"
              class="hl-input hl-mono"
            />
          </.setting_row>
          <.setting_row
            id="backup-keep-weekly-row"
            label="Weekly backups kept"
            help="Keeps the newest scheduled backup from each of the latest this many weeks (Monday to Sunday, UTC) that have one. 0 keeps none beyond the daily ones."
          >
            <input
              type="number"
              min="0"
              step="1"
              id="retention-keep-weekly"
              name="retention[keep_weekly]"
              value={@keep_weekly}
              aria-label="Weekly backups kept"
              class="hl-input hl-mono"
            />
          </.setting_row>
        </.settings_group>

        <.settings_group id="backups-recovery-key" title="Recovery key">
          <.setting_row
            id="recovery-key-row"
            label="Recovery key"
            help="Every backup is encrypted under this key. It exists only on this machine: store it in a password manager so backups can still be read on new hardware."
          >
            <.pill
              :if={@recovery_key_fingerprint && @recovery_key_confirmation == :confirmed}
              id="recovery-key-escrow"
              tone="success"
            >
              Stored off this machine
            </.pill>
            <.pill
              :if={@recovery_key_fingerprint && @recovery_key_confirmation != :confirmed}
              id="recovery-key-escrow"
              tone="warning"
            >
              {if @recovery_key_confirmation == :again, do: "Confirm again", else: "Not yet stored"}
            </.pill>
            <button
              :if={is_nil(@recovery_key_fingerprint)}
              type="button"
              id="generate-recovery-key"
              phx-click="generate_recovery_key"
              class="hl-btn hl-btn-sm hl-btn-primary"
            >
              {if @recovery_key_problem, do: "Generate a new key", else: "Generate recovery key"}
            </button>
            <:note :if={is_nil(@recovery_key_fingerprint) && is_nil(@recovery_key_problem)}>
              None yet. Generating one does not touch existing data.
            </:note>
            <:note :if={@recovery_key_fingerprint && @recovery_key_confirmation == :again}>
              <span id="recovery-key-confirm-again">
                You confirmed a key before, but earlier versions of HIAB could replace a missing key
                with a new one, so this may not be the key you stored. Reveal it and compare the two.
              </span>
            </:note>
          </.setting_row>
          <div :if={@recovery_key_problem} class="px-6 pb-4">
            <.notice id="recovery-key-problem" tone="error" title={@recovery_key_problem}>
              Nothing is backed up until there is a key. Put it back as the file recovery_key in
              HIAB's secrets directory, or generate a new one and store that. Backups made with
              the old key still need the old key.
            </.notice>
          </div>

          <.setting_row
            :if={@recovery_key_fingerprint}
            id="recovery-key-fingerprint-row"
            label="Fingerprint"
          >
            <span id="recovery-key-fingerprint" class="hl-mono">{@recovery_key_fingerprint}</span>
          </.setting_row>

          <.setting_row
            :if={@recovery_key_fingerprint && is_nil(@revealed_recovery_key)}
            id="recovery-key-reveal-row"
            label="Reveal recovery key"
            help="It is hidden again each time you leave the page."
          >
            <button
              type="button"
              id="reveal-recovery-key"
              phx-click="reveal_recovery_key"
              class="hl-btn hl-btn-sm hl-btn-secondary"
            >
              Reveal recovery key
            </button>
          </.setting_row>

          <%= if @revealed_recovery_key do %>
            <.setting_row
              id="recovery-key-revealed-row"
              label="Your recovery key"
              help={revealed_help(@recovery_key_confirmation)}
            >
              <div class="hl-row justify-end">
                <button
                  :if={@recovery_key_confirmation != :confirmed}
                  type="button"
                  id="confirm-recovery-key-escrow"
                  phx-click="confirm_recovery_key_escrow"
                  class="hl-btn hl-btn-sm hl-btn-primary"
                >
                  I've stored it safely
                </button>
                <button
                  type="button"
                  id="hide-recovery-key"
                  phx-click="hide_recovery_key"
                  class="hl-btn hl-btn-sm hl-btn-secondary"
                >
                  Hide
                </button>
              </div>
            </.setting_row>
            <div class="px-6 pb-4">
              <code
                id="recovery-key-value"
                class="hl-mono block rounded-md bg-base-300 px-4 py-3 text-ink break-all select-all"
              >
                {@revealed_recovery_key}
              </code>
            </div>
          <% end %>
        </.settings_group>

        <HomelabData.group
          data={@homelab_data}
          enabled?={@instance_backup_enabled?}
          time_of_day={@instance_backup_time}
        />
      </.form>
    </div>
    """
  end

  defp revealed_help(:confirmed), do: "It is hidden again each time you leave the page."
  defp revealed_help(:none), do: "Store it in a password manager, then confirm."

  defp revealed_help(:again) do
    "The same as the one you stored? Then confirm. If it is another, store this one too, then " <>
      "confirm, and keep the old one: backups made with it cannot be read without it."
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true, doc: "the row's label, the input's accessible name"
  attr :placeholder, :string, default: nil

  defp target_input(assigns) do
    ~H"""
    <input
      type="text"
      id={@field.id}
      name={@field.name}
      value={@field.value}
      placeholder={@placeholder}
      aria-label={@label}
      class="hl-input hl-mono"
    />
    """
  end
end
