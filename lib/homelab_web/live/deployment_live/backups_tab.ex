defmodule HomelabWeb.DeploymentLive.BackupsTab do
  @moduledoc """
  The Backups tab of a deployment: its backup jobs and the control that starts one now.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components

  alias Homelab.Backups

  attr :deployment, :map, required: true

  def tab(assigns) do
    ~H"""
    <div id="backups-tab" class="rounded-lg bg-base-100 border border-base-content/5 overflow-hidden">
      <div class="flex items-center justify-between px-4 py-3 border-b border-base-content/5">
        <h3 class="text-sm font-semibold text-base-content">Backups</h3>
        <.button
          id="backup-now"
          type="button"
          phx-click="trigger_backup"
          label="Back up"
          class="px-3 py-1.5 rounded-lg bg-primary text-primary-content text-sm font-medium hover:bg-primary/90 transition-colors"
        />
      </div>
      <div class="p-4">
        <table id="backups-table" class="w-full text-sm">
          <thead>
            <tr class="border-b border-base-content/10">
              <th class="text-left py-2 font-medium text-base-content/70">Status</th>
              <th class="text-left py-2 font-medium text-base-content/70">Scheduled</th>
              <th class="text-left py-2 font-medium text-base-content/70">Completed</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={job <- Backups.list_backup_jobs_for_deployment(@deployment.id)}
              id={"backup-job-#{job.id}"}
              class="border-b border-base-content/5"
            >
              <td class="py-2"><.status_pill status={job.status} /></td>
              <td class="py-2 text-base-content/70">{format_datetime(job.scheduled_at)}</td>
              <td class="py-2 text-base-content/70">{format_datetime(job.completed_at)}</td>
            </tr>
          </tbody>
        </table>
        <p
          :if={Backups.list_backup_jobs_for_deployment(@deployment.id) == []}
          id="backups-empty"
          class="text-sm text-base-content/50 py-4"
        >
          No backups yet.
        </p>
      </div>
    </div>
    """
  end
end
