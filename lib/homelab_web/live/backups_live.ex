defmodule HomelabWeb.BackupsLive do
  use HomelabWeb, :live_view

  import HomelabWeb.BackupComponents
  import HomelabWeb.LocalTime

  alias Homelab.Accounts
  alias Homelab.Tenants
  alias Homelab.Backups
  alias Homelab.Backups.Coverage
  alias Homelab.Backups.Failure
  alias Homelab.Backups.Keys
  alias Homelab.Services.BackupScheduler

  @impl true
  def mount(_params, _session, socket) do
    tenants = Tenants.list_active_tenants()
    backups = Backups.list_backup_jobs()

    if connected?(socket) do
      # Runs are written by the scheduler's tasks, so the page learns that one was
      # queued, started, finished or failed only by being told: of any deployment,
      # including one created after the page opened. Deployments created or deleted
      # since, and a destination changed in Settings, are announced on the same topic.
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic())

      # HIAB's own backups are in the repository beside the apps'.
      Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.Instance.topic())
    end

    socket =
      socket
      |> assign(:page_title, "Backups")
      # Members can open this page; running, restoring and deleting backups is for
      # administrators, by the predicate the router's RequireAdmin uses.
      |> assign(:admin?, Accounts.admin?(socket.assigns.current_user))
      |> assign(:tenants, tenants)
      |> assign(:backups, backups)
      # One row per deployment, re-read with the jobs; the Back up now menu lists the
      # same deployments.
      |> assign_coverage()
      |> assign(:snapshots, :loading)
      # Whether the repository is being read: `:no`, `:yes`, or `:again` when something
      # changed since and it has to be read once more.
      |> assign(:reading, :no)
      |> assign(:show_backup_dropdown, false)
      # The backup a restore is waiting on confirmation for, with the paths it replaces.
      |> assign(:confirm_restore, nil)

    {:ok, if(connected?(socket), do: reload_snapshots(socket), else: socket)}
  end

  @impl true
  def handle_async(:snapshots, {:ok, snapshots}, socket),
    do: {:noreply, snapshots_read(socket, snapshots)}

  def handle_async(:snapshots, {:exit, reason}, socket),
    do: {:noreply, snapshots_read(socket, {:error, reason})}

  # Written by looking at the repository, which this page may be doing.
  @impl true
  def handle_info(:archives_checked, socket), do: {:noreply, reload_jobs(socket)}

  # The repository's snapshots change with the jobs and deployments: a run that
  # completes writes one, and a deployment deleted, with its jobs, leaves its snapshots
  # with no deployment.
  def handle_info({:backup_job_changed, _deployment_id}, socket) do
    {:noreply, socket |> reload_jobs() |> reload_snapshots()}
  end

  def handle_info({:deployment_changed, _deployment_id}, socket) do
    {:noreply, socket |> reload_jobs() |> reload_snapshots()}
  end

  def handle_info({changed, _deployment_id}, socket)
      when changed in [:backup_schedule_changed, :backup_mounts_changed] do
    {:noreply, assign_coverage(socket)}
  end

  # The second also announces a recovery key that was confirmed.
  def handle_info(changed, socket)
      when changed in [:destination_changed, :instance_backup_changed] do
    {:noreply, socket |> assign_coverage() |> reload_snapshots()}
  end

  # The destination can take minutes to answer, or not to.
  defp reload_snapshots(%{assigns: %{reading: :no}} = socket) do
    socket
    |> assign(:reading, :yes)
    |> start_async(:snapshots, fn -> Backups.repo_snapshots() end)
  end

  defp reload_snapshots(socket), do: assign(socket, :reading, :again)

  defp snapshots_read(%{assigns: %{reading: reading}} = socket, snapshots) do
    socket = assign(socket, snapshots: snapshots, reading: :no)
    if reading == :again, do: reload_snapshots(socket), else: socket
  end

  defp reload_jobs(socket) do
    socket
    |> assign(:backups, Backups.list_backup_jobs())
    |> assign_coverage()
  end

  # `key_problem` is why none of the apps is protected, or nil.
  defp assign_coverage(socket),
    do: assign(socket, coverage: Backups.coverage(), key_problem: Keys.unconfirmed())

  # Every event on this page backs up, restores or deletes, or opens the control that
  # does, so a member sends none of them. The API draws the same line: creating a backup
  # and restoring one are behind RequireAdminApi.
  @impl true
  def handle_event(_event, _params, %{assigns: %{admin?: false}} = socket) do
    {:noreply,
     put_flash(socket, :error, "Only an administrator can back up, restore or delete backups.")}
  end

  def handle_event("toggle_backup_dropdown", _params, socket) do
    {:noreply, assign(socket, :show_backup_dropdown, !socket.assigns.show_backup_dropdown)}
  end

  def handle_event("close_backup_dropdown", _params, socket) do
    {:noreply, assign(socket, :show_backup_dropdown, false)}
  end

  # A restore stops the app and replaces what is in its volumes and folders, so it asks
  # first and names them. A backup that cannot be restored says why instead.
  def handle_event("confirm_restore", %{"backup_id" => backup_id}, socket) do
    with {:ok, job} <- Backups.get_backup_job(backup_id),
         :ok <- Backups.check_restorable(job) do
      {:noreply, assign(socket, :confirm_restore, %{job: job, paths: Backups.restore_paths(job)})}
    else
      {:error, reason} -> {:noreply, refuse_restore(socket, reason)}
    end
  end

  def handle_event("cancel_restore", _params, socket) do
    {:noreply, assign(socket, :confirm_restore, nil)}
  end

  def handle_event("trigger_backup", %{"deployment_id" => deployment_id}, socket) do
    deployment_id = String.to_integer(deployment_id)

    case Backups.create_backup_job(%{
           deployment_id: deployment_id,
           scheduled_at: DateTime.utc_now()
         }) do
      {:ok, _job} ->
        # The scheduler runs it, as it does every other backup; the menu shows the run
        # queued and then running, and its History row shows how it ended.
        BackupScheduler.check_now()

        {:noreply,
         socket
         |> reload_jobs()
         |> assign(:show_backup_dropdown, false)
         |> put_flash(:info, "Backup triggered.")}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Failed to create backup job")}
    end
  end

  def handle_event("restore", %{"backup_id" => backup_id}, socket) do
    socket = assign(socket, :confirm_restore, nil)

    case Backups.request_restore(backup_id) do
      {:ok, _restore} ->
        # The scheduler runs it; the backup's History row follows it to its end.
        BackupScheduler.check_now()
        {:noreply, socket |> reload_jobs() |> put_flash(:info, "Restore started.")}

      {:error, reason} ->
        {:noreply, refuse_restore(socket, reason)}
    end
  end

  def handle_event("delete_backup", %{"backup_id" => backup_id}, socket) do
    case Backups.get_backup_job(backup_id) do
      {:ok, %{status: :running}} ->
        {:noreply, put_flash(socket, :error, "Can't delete a backup while it's running.")}

      {:ok, job} ->
        if Backups.being_restored?(job) do
          {:noreply,
           put_flash(socket, :error, "Can't delete a backup while it's being restored.")}
        else
          Backups.delete_backup_job(job)

          {:noreply,
           socket
           |> assign(:backups, Backups.list_backup_jobs())
           |> put_flash(:info, "Backup job deleted. The remote snapshot was not removed.")}
        end

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Backup not found.")}
    end
  end

  defp refuse_restore(socket, :not_found), do: put_flash(socket, :error, "Backup not found.")

  defp refuse_restore(socket, reason) do
    %{summary: summary, fix: fix} = Failure.describe(reason)
    put_flash(socket, :error, [summary, fix] |> Enum.reject(&is_nil/1) |> Enum.join(" "))
  end

  defp format_size(nil), do: "—"
  defp format_size(0), do: "—"
  defp format_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_size(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_size(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :in_flight, in_flight(assigns.backups, DateTime.utc_now()))

    ~H"""
    <Layouts.app
      flash={@flash}
      page_title={@page_title}
      tenants={@tenants}
      current_user={@current_user}
      notification_count={@notification_count}
      notifications={@notifications}
      system_status={@system_status}
    >
      <.page_header id="backups-header" title="Backups">
        <:actions :if={@admin?}>
          <%!-- Bound only while open, the way `overflow_menu` closes: Escape and a click
                outside the menu close it. --%>
          <div
            id="backup-now"
            class="hl-more"
            phx-click-away={@show_backup_dropdown && "close_backup_dropdown"}
            phx-window-keydown={@show_backup_dropdown && "close_backup_dropdown"}
            phx-key={@show_backup_dropdown && "escape"}
          >
            <button
              id="backup-now-button"
              type="button"
              class="hl-btn hl-btn-primary hl-btn-lifted"
              phx-click="toggle_backup_dropdown"
              aria-haspopup="menu"
              aria-expanded={to_string(@show_backup_dropdown)}
              aria-controls="backup-dropdown"
            >
              <.icon name="hero-plus" class="hl-icon size-4" />Back up now<.icon
                name="hero-chevron-down-mini"
                class="hl-icon size-4"
              />
            </button>
            <div
              :if={@show_backup_dropdown}
              id="backup-dropdown"
              class="hl-menu whitespace-nowrap"
              role="menu"
              aria-label="Back up an app"
            >
              <%!-- Each app's entry says whether a run of it is already under way, read
                    from its jobs as they change. --%>
              <button
                :for={%{deployment: d} <- @coverage}
                id={"backup-now-#{d.id}"}
                type="button"
                role="menuitem"
                phx-click="trigger_backup"
                phx-value-deployment_id={d.id}
                disabled={Map.has_key?(@in_flight, d.id)}
              >
                {d.app_template.name} ({d.tenant.name})
                <%= case Map.get(@in_flight, d.id) do %>
                  <% :running -> %>
                    <span id={"backup-now-#{d.id}-state"} class="hl-subtle">
                      <.icon name="hero-arrow-path" class="hl-icon size-4 animate-spin" />Backing up…
                    </span>
                  <% :queued -> %>
                    <span id={"backup-now-#{d.id}-state"} class="hl-subtle">
                      <.icon name="hero-clock" class="hl-icon size-4" />Backup queued
                    </span>
                  <% nil -> %>
                <% end %>
              </button>
              <p :if={@coverage == []} id="backup-dropdown-empty" class="hl-subtle px-3 py-2">
                Nothing is deployed yet.
              </p>
            </div>
          </div>
        </:actions>
      </.page_header>

      <section id="coverage" aria-labelledby="coverage-heading">
        <.section_heading id="coverage-heading" title="Coverage">
          <:actions :if={@coverage != []}>
            <span id="coverage-count" class="hl-subtle">
              {Enum.count(@coverage, &(&1.state == :protected))} of {Enum.count(
                @coverage,
                &(&1.state != :nothing)
              )} protected
            </span>
          </:actions>
        </.section_heading>

        <div :if={@key_problem && Enum.any?(@coverage, &(&1.state != :nothing))} class="mb-4">
          <.recovery_key_notice
            id="coverage-recovery-key"
            reason={@key_problem}
            admin?={@admin?}
          />
        </div>

        <.table_well
          :if={@coverage != []}
          id="coverage-table"
          rows={@coverage}
          row_id={&"coverage-#{&1.deployment.id}"}
        >
          <:col :let={row} label="App">
            <.link navigate={~p"/deployments/#{row.deployment.id}?tab=backups"}>
              {row.deployment.app_template.name}
            </.link>
          </:col>
          <:col :let={row} label="Space">{row.deployment.tenant.name}</:col>
          <:col :let={row} label="Schedule">
            <span :if={scheduled?(row)} id={"coverage-#{row.deployment.id}-schedule"}>
              Daily at
              <.local_time
                id={"coverage-#{row.deployment.id}-schedule-time"}
                at={row.schedule.next_run_at}
                format="time"
              />
            </span>
            <span
              :if={!scheduled?(row)}
              id={"coverage-#{row.deployment.id}-schedule"}
              class="hl-subtle"
            >
              Off
            </span>
          </:col>
          <:col :let={row} label="Last backup">
            <span :if={row.last_completed_at} class="hl-mono">
              <.local_time
                id={"coverage-#{row.deployment.id}-last"}
                at={row.last_completed_at}
                format="numeric"
              />
            </span>
            <span :if={!row.last_completed_at}>{last_backup_label(row)}</span>
          </:col>
          <:col :let={row} label="Status">
            <.pill tone={coverage_tone(row.state)}>{coverage_label(row.state)}</.pill>
            <%!-- The app's Volumes tab has the question, or the mounts no backup holds. --%>
            <.link
              :if={row.state in [:action_needed, :partial]}
              id={"coverage-#{row.deployment.id}-volumes"}
              navigate={~p"/deployments/#{row.deployment.id}?tab=volumes"}
              class="hl-subtle ml-2"
            >
              Volumes
            </.link>
          </:col>
        </.table_well>

        <.empty_state
          :if={@coverage == []}
          id="coverage-empty"
          icon="hero-shield-check"
          title="Nothing is deployed yet"
        >
          Each app you deploy appears here with whether a backup protects it.
        </.empty_state>
      </section>

      <section id="repository" aria-labelledby="repository-heading">
        <.section_heading id="repository-heading" title="Repository">
          <:actions :if={match?({:ok, _}, @snapshots)}>
            <span id="repository-count" class="hl-subtle">
              {snapshot_count(@snapshots)}
            </span>
          </:actions>
        </.section_heading>

        <div :if={@snapshots == :loading} id="repository-loading" class="hl-table-well">
          <p class="hl-row hl-muted px-4 py-3">
            <span class="hl-spin"><.icon name="hero-arrow-path" class="hl-icon size-4" /></span>
            Reading the backup repository…
          </p>
        </div>

        <.notice
          :if={match?({:error, _}, @snapshots)}
          id="repository-error"
          tone="error"
          title="Could not read the repository"
        >
          Check the backup destination under Settings → Backups.
          <:details>{inspect(elem(@snapshots, 1))}</:details>
        </.notice>

        <.table_well
          :if={match?({:ok, [_ | _]}, @snapshots)}
          id="repository-table"
          rows={Enum.with_index(elem(@snapshots, 1))}
          row_id={fn {_snapshot, index} -> "snapshot-#{index}" end}
          row_item={fn {snapshot, _index} -> snapshot end}
        >
          <:col :let={snapshot} label="Snapshot" mono>{snapshot.key}</:col>
          <:col :let={snapshot} label="Size" num>
            <span class="whitespace-nowrap">{format_size(snapshot.bytes)}</span>
          </:col>
          <:col :let={snapshot} label="Status">
            <.pill :if={snapshot.state == :orphaned} tone="warning">No deployment</.pill>
            <.pill :if={snapshot.state == :tracked} tone="neutral">Tracked</.pill>
            <.pill :if={snapshot.state == :instance} tone="neutral">HIAB</.pill>
            <.pill :if={snapshot.state == :unrecorded} tone="warning">No record</.pill>
            <.pill :if={snapshot.state == :other_key} tone="warning">Needs another key</.pill>
            <.pill :if={snapshot.state == :unreadable} tone="error">Damaged</.pill>
            <.pill :if={snapshot.state == :not_recorded} tone="error">Could not be recorded</.pill>
            <span :if={snapshot.names} class="hl-subtle ml-2">
              {snapshot.names.app} in {snapshot.names.space}
            </span>
          </:col>
        </.table_well>

        <.empty_state
          :if={@snapshots == {:ok, []}}
          id="repository-empty"
          icon="hero-archive-box"
          title="The repository holds no snapshots"
        >
          Back up now writes the first one.
        </.empty_state>
      </section>

      <section id="history" aria-labelledby="history-heading">
        <.section_heading id="history-heading" title="History">
          <:actions :if={@backups != []}>
            <span id="history-count" class="hl-subtle">
              {length(@backups)} {if length(@backups) == 1, do: "run", else: "runs"}
            </span>
          </:actions>
        </.section_heading>

        <.table_well
          :if={@backups != []}
          id="backup-runs"
          rows={@backups}
          row_id={&"backup-#{&1.id}"}
        >
          <:col :let={backup} label="App">{backup.deployment.app_template.name}</:col>
          <:col :let={backup} label="Space">{backup.deployment.tenant.name}</:col>
          <:col :let={backup} label="Status">
            <.status_pill status={backup.status} />
            <.failure_detail
              :if={backup.status == :failed}
              id={"backup-error-#{backup.id}"}
              message={backup.error_message}
            />
            <.archive_state id={"backup-archive-#{backup.id}"} backup={backup} />
            <.restore_state id={"backup-restore-#{backup.id}"} restores={backup.restores} />
            <p
              :if={backup.prune_blocked}
              id={"backup-kept-#{backup.id}"}
              class="mt-1 max-w-md text-xs leading-4 hl-subtle"
            >
              Retention can't delete this backup: {backup.prune_blocked}
            </p>
          </:col>
          <:col :let={backup} label="Trigger">
            <span id={"backup-trigger-#{backup.id}"}>{trigger_label(backup.trigger)}</span>
          </:col>
          <:col :let={backup} label="Size" num>
            <% size = format_size(backup.size_bytes) %>
            <span class={["whitespace-nowrap", size == "—" && "hl-ink-faint"]}>{size}</span>
          </:col>
          <:col :let={backup} label="Created">
            <span class="whitespace-nowrap">
              <.local_time id={"backup-created-#{backup.id}"} at={backup.scheduled_at} />
            </span>
          </:col>
          <:action :let={backup} :if={@admin?}>
            <button
              :if={backup.status == :completed && backup.snapshot_id && not Coverage.lost?(backup)}
              id={"restore-#{backup.id}"}
              type="button"
              class="hl-btn hl-btn-sm hl-btn-secondary"
              phx-click="confirm_restore"
              phx-value-backup_id={backup.id}
            >
              Restore…
            </button>
            <button
              :if={backup.status != :running}
              id={"delete-backup-#{backup.id}"}
              type="button"
              class="hl-btn hl-btn-sm hl-btn-danger"
              phx-click="delete_backup"
              phx-value-backup_id={backup.id}
              data-confirm="Delete this backup job record? The remote snapshot is not deleted."
            >
              Delete
            </button>
          </:action>
        </.table_well>

        <.empty_state
          :if={@backups == []}
          id="backups-empty"
          icon="hero-archive-box"
          title="No backups yet"
        >
          Back up now archives an app's data to the backup destination.
        </.empty_state>
      </section>

      <.dialog
        :if={@confirm_restore}
        id="restore-dialog"
        icon="hero-arrow-path"
        title={"Restore #{@confirm_restore.job.deployment.app_template.name} from this backup?"}
        on_cancel="cancel_restore"
      >
        <p id="restore-dialog-from" class="hl-subtle">
          Backup from
          <.local_time
            id="restore-dialog-from-at"
            at={@confirm_restore.job.scheduled_at}
          />
        </p>
        <p class="hl-muted">
          The app stops, and everything in these is replaced with this backup's copy. Files
          written there since the backup are deleted.
        </p>
        <ul id="restore-dialog-paths" class="hl-mono space-y-1 break-all">
          <li :for={path <- @confirm_restore.paths}>{path}</li>
        </ul>
        <:actions>
          <button id="restore-cancel" type="button" class="hl-btn" phx-click="cancel_restore">
            Keep it
          </button>
          <button
            id="restore-confirm"
            type="button"
            class="hl-btn hl-btn-confirm"
            phx-click="restore"
            phx-value-backup_id={@confirm_restore.job.id}
          >
            Restore now
          </button>
        </:actions>
      </.dialog>
    </Layouts.app>
    """
  end

  # Deployments with a run under way: `:running` once the scheduler has started one,
  # `:queued` while one is due and waiting to be picked up. A run scheduled for later is
  # neither. Same reading as the deployment page's Backups tab.
  defp in_flight(jobs, now) do
    jobs
    |> Enum.group_by(& &1.deployment_id)
    |> Enum.flat_map(fn {deployment_id, runs} ->
      cond do
        Enum.any?(runs, &(&1.status == :running)) ->
          [{deployment_id, :running}]

        Enum.any?(
          runs,
          &(&1.status == :pending and DateTime.compare(&1.scheduled_at, now) != :gt)
        ) ->
          [{deployment_id, :queued}]

        true ->
          []
      end
    end)
    |> Map.new()
  end

  attr :status, :atom, required: true

  defp status_pill(assigns) do
    ~H"""
    <.pill tone={status_tone(@status)}>{format_status(@status)}</.pill>
    """
  end

  defp status_tone(:completed), do: "success"
  defp status_tone(:running), do: "info"
  defp status_tone(:in_progress), do: "info"
  defp status_tone(:failed), do: "error"
  defp status_tone(:pending), do: "warning"
  defp status_tone(_), do: "neutral"

  defp format_status(:completed), do: "Completed"
  defp format_status(:running), do: "In progress"
  defp format_status(:in_progress), do: "In progress"
  defp format_status(:failed), do: "Failed"
  defp format_status(:pending), do: "Pending"
  defp format_status(status), do: to_string(status)

  defp coverage_label(:protected), do: "Protected"
  defp coverage_label(:partial), do: "Partly protected"
  defp coverage_label(:action_needed), do: "Action needed"
  defp coverage_label(:never_succeeded), do: "Never succeeded"
  defp coverage_label(:unprotected), do: "Unprotected"
  defp coverage_label(:unchecked), do: "Could not be checked"
  defp coverage_label(:nothing), do: "Nothing to back up"

  # A deployment whose every run failed is no more protected than one never backed up.
  defp coverage_tone(:protected), do: "success"
  defp coverage_tone(state) when state in [:partial, :action_needed, :unchecked], do: "warning"
  defp coverage_tone(state) when state in [:never_succeeded, :unprotected], do: "error"
  defp coverage_tone(:nothing), do: "neutral"

  defp last_backup_label(%{jobs: []}), do: "Never run"

  defp last_backup_label(%{jobs: jobs}) do
    cond do
      not Enum.any?(jobs, &Coverage.lost?/1) -> "No successful run"
      Enum.any?(jobs, &(&1.archive_state in [:damaged, :other_key])) -> "None can be restored"
      true -> "None at the destination"
    end
  end

  defp scheduled?(%{schedule: %{enabled: true}}), do: true
  defp scheduled?(_row), do: false

  defp trigger_label(:scheduled), do: "Schedule"
  defp trigger_label(:manual), do: "Back up now"

  defp snapshot_count({:ok, snapshots}) do
    total = length(snapshots)
    orphaned = Enum.count(snapshots, &(&1.state == :orphaned))
    noun = if total == 1, do: "snapshot", else: "snapshots"

    case orphaned do
      0 -> "#{total} #{noun}"
      _ -> "#{total} #{noun} · #{orphaned} with no deployment"
    end
  end
end
