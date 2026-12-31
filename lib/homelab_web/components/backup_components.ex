defmodule HomelabWeb.BackupComponents do
  @moduledoc """
  What the Backups page and the tabs of a deployment both say about backups: under a run's
  result, and when no app is protected.
  """
  use Phoenix.Component

  import HomelabWeb.CoreComponents, only: [icon: 1]
  import HomelabWeb.DesignComponents, only: [notice: 1]
  import HomelabWeb.LocalTime

  alias Homelab.Backups.Failure

  @doc """
  Why a run failed, as `Homelab.Backups.Failure.to_message/1` stored it: the condition,
  the next action when there is one, and the original term behind Details.
  """
  attr :id, :string, required: true
  attr :message, :string, default: nil

  def failure_detail(assigns) do
    assigns = assign(assigns, :failure, Failure.from_message(assigns.message))

    ~H"""
    <div id={@id} class="mt-1 max-w-md space-y-1 text-xs leading-4">
      <p class="hl-ink-error">{@failure.summary}</p>
      <p :if={@failure.fix} class="hl-subtle">{@failure.fix}</p>
      <details :if={@failure.detail != ""}>
        <summary class="hl-subtle cursor-pointer">Details</summary>
        <code class="hl-mono break-all whitespace-pre-wrap">{@failure.detail}</code>
      </details>
    </div>
    """
  end

  @doc "Why no app is protected while the recovery key is not confirmed, and what to do."
  attr :id, :string, required: true

  attr :reason, :any,
    required: true,
    doc: "what `Homelab.Backups.Keys.unconfirmed/0` returned, and not nil"

  attr :admin?, :boolean, required: true, doc: "whether the viewer can open Settings"

  def recovery_key_notice(assigns) do
    assigns = assign(assigns, :failure, Failure.describe(assigns.reason))

    ~H"""
    <.notice id={@id} tone="warning" title={"Not protected: #{key_step(@reason)}"}>
      {@failure.summary} {@failure.fix}
      <.link
        :if={@admin?}
        navigate="/settings?section=backups"
        class="font-medium text-[color:var(--primary-text)] hover:underline"
      >
        Open Settings
      </.link>
    </.notice>
    """
  end

  defp key_step(:recovery_key_not_stored), do: "store the recovery key"
  defp key_step(:recovery_key_confirm_again), do: "confirm the recovery key"
  defp key_step(:recovery_key_missing), do: "the recovery key is missing"
  defp key_step({:recovery_key_unreadable, _reason}), do: "the recovery key is unreadable"

  @doc "What stands in the way of restoring a completed backup, or nothing."
  attr :id, :string, required: true
  attr :backup, :map, required: true, doc: "the `BackupJob`"

  def archive_state(%{backup: %{status: :completed, archive_state: :missing}} = assigns) do
    ~H"""
    <p id={@id} class="mt-1 max-w-md text-xs leading-4 hl-ink-error">
      Not at the backup destination, so it cannot be restored.
    </p>
    """
  end

  def archive_state(%{backup: %{status: :completed, archive_state: :damaged}} = assigns) do
    ~H"""
    <p id={@id} class="mt-1 max-w-md text-xs leading-4 hl-ink-error">
      Not the size it was written with, so a part of it is gone and it cannot be restored.
    </p>
    """
  end

  def archive_state(%{backup: %{status: :completed, archive_state: :other_key}} = assigns) do
    ~H"""
    <p id={@id} class="mt-1 max-w-md text-xs leading-4 hl-ink-error">
      Needs another key. It was made under a recovery key that HIAB does not have now.
    </p>
    """
  end

  def archive_state(%{backup: %{status: :completed, archive_state: :no_manifest}} = assigns) do
    ~H"""
    <p id={@id} class="mt-1 max-w-md text-xs leading-4 hl-ink-error">
      Cannot be restored without this HIAB: the file that opens it is gone from the
      destination, and could not be written again.
    </p>
    """
  end

  def archive_state(%{backup: %{status: :completed, archive_state: :unchecked}} = assigns) do
    ~H"""
    <p id={@id} class="mt-1 max-w-md text-xs leading-4 hl-subtle">
      Not checked whether it is still at the backup destination.
    </p>
    """
  end

  def archive_state(assigns), do: ~H""

  @doc "How the backup's latest restore went, or nothing when it was never restored."
  attr :id, :string, required: true
  attr :restores, :list, required: true, doc: "the backup's `RestoreRun`s, newest first"

  def restore_state(%{restores: []} = assigns), do: ~H""

  def restore_state(assigns) do
    assigns = assign(assigns, :restore, hd(assigns.restores))

    ~H"""
    <div id={@id} class="mt-1 text-xs leading-4">
      <%= case @restore.status do %>
        <% :pending -> %>
          <p class="hl-subtle">
            <.icon name="hero-clock" class="hl-icon size-4" />Restore queued
          </p>
        <% :running -> %>
          <p class="hl-subtle">
            <.icon name="hero-arrow-path" class="hl-icon size-4 animate-spin" />Restoring…
          </p>
        <% :completed -> %>
          <p class="hl-subtle">
            Restored <.local_time id={"#{@id}-at"} at={@restore.completed_at} format="short" />
          </p>
        <% :failed -> %>
          <p class="hl-ink-error">Restore failed</p>
          <.failure_detail id={"#{@id}-failure"} message={@restore.error_message} />
      <% end %>
    </div>
    """
  end
end
