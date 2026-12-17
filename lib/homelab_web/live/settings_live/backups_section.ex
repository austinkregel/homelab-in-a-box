defmodule HomelabWeb.SettingsLive.BackupsSection do
  @moduledoc """
  The Backups section of Settings: where archives are written, and the recovery key
  every backup is encrypted under.
  """
  use HomelabWeb, :html

  attr :backup_target_status, :any, required: true
  attr :backup_target_form, :map, required: true
  attr :backup_target_kind, :string, required: true
  attr :recovery_key_fingerprint, :string, required: true
  attr :recovery_key_escrowed?, :boolean, required: true
  attr :revealed_recovery_key, :string, required: true

  def section(assigns) do
    ~H"""
    <div class="p-4 space-y-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">Backups</h2>

      <div class="rounded-xl border border-base-content/[0.08] bg-base-100 p-5">
        <div class="flex items-start justify-between gap-4 mb-4">
          <div>
            <h3 class="text-sm font-semibold text-base-content">Destination</h3>
            <p class="text-xs text-base-content/60 mt-1 max-w-xl leading-relaxed">
              Where archives are written. A local disk protects a volume; object storage
              is what survives losing this machine.
            </p>
          </div>
          <span
            class={[
              "shrink-0 px-2.5 py-1 rounded-lg text-xs font-medium",
              match?({:ok, _, _}, @backup_target_status) && "bg-success/15 text-success",
              !match?({:ok, _, _}, @backup_target_status) && "bg-warning/15 text-warning"
            ]}
            id="backup-target-status"
          >
            {case @backup_target_status do
              {:ok, module, _} -> module.display_name()
              {:error, _} -> "Not configured"
            end}
          </span>
        </div>

        <.form
          for={@backup_target_form}
          id="backup-target-form"
          phx-submit="save_backup_target"
          class="space-y-4"
        >
          <div class="flex gap-2">
            <button
              :for={{value, label} <- [{"local_disk", "Local disk"}, {"s3", "S3-compatible"}]}
              type="button"
              id={"backup-kind-#{value}"}
              phx-click="select_backup_target_kind"
              phx-value-kind={value}
              class={[
                "px-3 py-1.5 rounded-lg text-sm font-medium transition-colors cursor-pointer border",
                @backup_target_kind == value && "border-primary bg-primary/10 text-primary",
                @backup_target_kind != value &&
                  "border-base-content/[0.12] text-base-content/60 hover:bg-base-content/[0.04]"
              ]}
            >
              {label}
            </button>
          </div>

          <input type="hidden" name="target[kind]" value={@backup_target_kind} />

          <div :if={@backup_target_kind == "local_disk"}>
            <.input
              field={@backup_target_form[:root]}
              type="text"
              label="Backup root"
              placeholder="/srv/homelab/backups"
            />
            <p class="text-xs text-base-content/50 mt-1.5 leading-relaxed">
              An absolute host path, bind-mounted into this container at the same path.
            </p>
          </div>

          <div :if={@backup_target_kind == "s3"} class="grid grid-cols-2 gap-3">
            <.input
              field={@backup_target_form[:s3_endpoint]}
              type="text"
              label="Endpoint"
              placeholder="https://s3.us-west-002.backblazeb2.com"
            />
            <.input field={@backup_target_form[:s3_bucket]} type="text" label="Bucket" />
            <.input
              field={@backup_target_form[:s3_region]}
              type="text"
              label="Region"
              placeholder="us-east-1"
            />
            <.input
              field={@backup_target_form[:s3_prefix]}
              type="text"
              label="Prefix"
              placeholder="homelab"
            />
            <.input field={@backup_target_form[:s3_access_key_id]} type="text" label="Access key" />
            <.input
              field={@backup_target_form[:s3_secret_access_key]}
              type="password"
              label="Secret key"
              placeholder="unchanged"
            />
            <div class="col-span-2">
              <.input
                field={@backup_target_form[:s3_storage_class]}
                type="text"
                label="Storage class"
                placeholder="STANDARD"
              />
              <p class="text-xs text-base-content/50 mt-1.5 leading-relaxed">
                GLACIER_IR or DEEP_ARCHIVE cost less to keep and take hours to read back.
              </p>
            </div>
          </div>

          <div>
            <.input
              field={@backup_target_form[:compression]}
              type="select"
              label="Compression"
              options={[{"gzip", "gzip"}, {"None", "none"}]}
            />
            <p class="text-xs text-base-content/50 mt-1.5 leading-relaxed">
              Already-compressed libraries (FLAC, MP4) will not shrink, so gzip costs CPU
              for nothing on those.
            </p>
          </div>

          <button
            type="submit"
            id="save-backup-target"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:shadow-md transition-all cursor-pointer"
          >
            Save destination
          </button>
        </.form>
      </div>

      <div class="rounded-xl border border-base-content/[0.08] bg-base-100 p-5">
        <div class="flex items-start justify-between gap-4 mb-3">
          <div>
            <h3 class="text-sm font-semibold text-base-content">Recovery key</h3>
            <p class="text-xs text-base-content/60 mt-1 max-w-xl leading-relaxed">
              Every backup and the instance bundle are encrypted under this key. It exists
              nowhere but this machine — store it in a password manager, with the bundle
              location, and you can rebuild this instance on new hardware from the two.
            </p>
          </div>
          <span
            :if={@recovery_key_fingerprint}
            class={[
              "shrink-0 px-2.5 py-1 rounded-lg text-xs font-medium",
              @recovery_key_escrowed? && "bg-success/15 text-success",
              !@recovery_key_escrowed? && "bg-warning/15 text-warning"
            ]}
          >
            {if @recovery_key_escrowed?, do: "Stored off this machine", else: "Not yet stored"}
          </span>
        </div>

        <div :if={is_nil(@recovery_key_fingerprint)} class="mt-4">
          <p class="text-sm text-base-content/70 mb-3">
            No recovery key yet. Generating one takes a moment and does not touch existing data.
          </p>
          <button
            type="button"
            id="generate-recovery-key"
            phx-click="generate_recovery_key"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:shadow-md transition-all cursor-pointer"
          >
            Generate recovery key
          </button>
        </div>

        <div :if={@recovery_key_fingerprint} class="mt-4 space-y-4">
          <div class="flex items-center gap-2 text-xs">
            <span class="text-base-content/50">Fingerprint</span>
            <code class="px-2 py-0.5 rounded bg-base-content/[0.06] font-mono text-base-content/80">
              {@recovery_key_fingerprint}
            </code>
          </div>

          <div :if={is_nil(@revealed_recovery_key)}>
            <button
              type="button"
              id="reveal-recovery-key"
              phx-click="reveal_recovery_key"
              class="px-4 py-2 rounded-lg border border-base-content/[0.12] text-sm font-medium text-base-content hover:bg-base-content/[0.04] transition-colors cursor-pointer"
            >
              Reveal recovery key
            </button>
          </div>

          <div :if={@revealed_recovery_key} class="space-y-3">
            <code
              id="recovery-key-value"
              class="block px-4 py-3 rounded-lg bg-base-content/[0.06] font-mono text-sm text-base-content break-all leading-relaxed select-all"
            >
              {@revealed_recovery_key}
            </code>
            <div class="flex items-center gap-2">
              <button
                :if={!@recovery_key_escrowed?}
                type="button"
                id="confirm-recovery-key-escrow"
                phx-click="confirm_recovery_key_escrow"
                class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:shadow-md transition-all cursor-pointer"
              >
                I've stored it safely
              </button>
              <button
                type="button"
                id="hide-recovery-key"
                phx-click="hide_recovery_key"
                class="px-4 py-2 rounded-lg border border-base-content/[0.12] text-sm font-medium text-base-content hover:bg-base-content/[0.04] transition-colors cursor-pointer"
              >
                Hide
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
