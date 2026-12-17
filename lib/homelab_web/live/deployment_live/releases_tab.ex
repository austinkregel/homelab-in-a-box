defmodule HomelabWeb.DeploymentLive.ReleasesTab do
  @moduledoc """
  The Releases tab of a deployment: its release history, each release's steps grouped
  by stage, and the re-run control. A companion with no release of its own shows the
  app release that provisions it.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components

  alias Homelab.Deployments.ReleaseStep

  attr :releases, :list, required: true
  attr :driving_release, :any, required: true
  attr :step_subjects, :map, required: true

  def tab(assigns) do
    ~H"""
    <div id="releases-tab" class="space-y-4">
      <div class="flex items-center justify-between">
        <p class="text-xs text-base-content/40">
          Each release runs an ordered set of steps. A failed step stops the deploy — fix the cause and re-run.
        </p>
        <.redeploy_button
          id="releases-redeploy"
          release={@driving_release}
          size="px-3 py-1.5 text-xs"
          subjects={@step_subjects}
        />
      </div>

      <%!-- App deployments have their own release history. --%>
      <.release_card :for={release <- @releases} release={release} subjects={@step_subjects} />

      <%!-- Companion deployments (db/redis) have no release of their own —
            surface the app's release that provisions them, so their state and
            errors are visible instead of a bare "no releases yet". --%>
      <div :if={@releases == [] && @driving_release} id="releases-driving">
        <p class="text-xs text-base-content/50 mb-2">
          This deployment is provisioned as part of another release:
        </p>
        <.release_card release={@driving_release} subjects={@step_subjects} />
      </div>

      <p
        :if={@releases == [] && is_nil(@driving_release)}
        id="releases-empty"
        class="text-sm text-base-content/50 py-4"
      >
        No releases yet. Multi-step deploys and adoptions appear here as they run.
      </p>
    </div>
    """
  end

  # Icon for a release step's status.
  defp step_icon(:completed), do: {"hero-check-circle", "text-success"}
  defp step_icon(:running), do: {"hero-arrow-path", "text-info animate-spin"}
  defp step_icon(:failed), do: {"hero-exclamation-circle", "text-error"}
  defp step_icon(:compensating), do: {"hero-arrow-uturn-left", "text-warning"}
  defp step_icon(:compensated), do: {"hero-arrow-uturn-left", "text-base-content/40"}
  defp step_icon(:skipped), do: {"hero-minus-circle", "text-base-content/40"}
  defp step_icon(_pending), do: {"hero-clock", "text-base-content/30"}

  # The steps in lifecycle order, grouped by stage. Releases planned before stages
  # existed carry none, and render as one flat list.
  defp staged_steps(release) do
    release.steps
    |> Enum.sort_by(& &1.position)
    |> Enum.group_by(& &1.stage)
    |> in_stage_order()
  end

  defp in_stage_order(%{nil => steps} = grouped) when map_size(grouped) == 1,
    do: [{nil, steps}]

  defp in_stage_order(grouped),
    do: Enum.flat_map(ReleaseStep.stages() ++ [nil], &stage_group(grouped, &1))

  defp stage_group(grouped, stage) do
    case grouped[stage] do
      nil -> []
      steps -> [{stage, steps}]
    end
  end

  defp stage_label(:prepare), do: "Prepare"
  defp stage_label(:dependencies), do: "Dependencies"
  defp stage_label(:workload), do: "Workload"
  defp stage_label(:namespace), do: "Shared network namespace"
  defp stage_label(:naming), do: "Naming"
  defp stage_label(:reachability), do: "Reachability"
  defp stage_label(:verification), do: "Verification"
  defp stage_label(_stage), do: "Steps"

  # A step's message is styled by what KIND of message it is: a failure, a condition
  # that did not hold, or a note from a step that succeeded anyway.
  defp reason_classes("error"), do: "text-error"
  defp reason_classes("note"), do: "text-warning"
  defp reason_classes(_skipped), do: "text-base-content/50"

  # What KIND of event this release was, which its steps cannot say: a config save and a
  # first deploy of an app with no companions plan an identical list. Only the planner
  # knew, so it writes `plan["kind"]` and this reads it back.
  #
  # Unlabelled means a plain deploy — every release planned before this badge existed,
  # plus `deploy_release/2` itself, which needs no badge because it is the default thing
  # a release is.
  defp release_kind(%{plan: %{"kind" => "reconfigure"}}),
    do: {"Config change", "bg-info/10 text-info"}

  defp release_kind(%{plan: %{"kind" => "adoption"}}),
    do: {"Adoption", "bg-secondary/10 text-secondary"}

  defp release_kind(_release), do: {"Deploy", "bg-base-content/5 text-base-content/50"}

  # One release: header (status + kind + time + lease), any release-level error, then the
  # ordered steps with per-step status and error.
  attr :release, :map, required: true
  attr :subjects, :map, default: %{}

  defp release_card(assigns) do
    ~H"""
    <div
      id={"release-#{@release.id}"}
      class="rounded-lg bg-base-100 border border-base-content/5 overflow-hidden"
    >
      <div class="flex items-center justify-between px-4 py-3 border-b border-base-content/5">
        <div class="flex items-center gap-3">
          <.status_pill status={@release.status} />
          <% {kind_label, kind_class} = release_kind(@release) %>
          <span class={["text-[11px] font-medium px-2 py-0.5 rounded-full", kind_class]}>
            {kind_label}
          </span>
          <span class="text-xs text-base-content/40">
            {Calendar.strftime(@release.inserted_at, "%b %d, %Y %H:%M")}
          </span>
        </div>
        <span :if={@release.lease_owner} class="text-[11px] text-base-content/40 font-mono">
          lease: {@release.lease_owner}
        </span>
      </div>

      <div
        :if={@release.error_message}
        class={[
          "px-4 py-2 text-xs border-b",
          if(@release.status == :superseded,
            do: "bg-base-200/50 text-base-content/50 border-base-content/5",
            else: "bg-error/5 text-error border-error/10"
          )
        ]}
      >
        {@release.error_message}
      </div>

      <div :for={{stage, steps} <- staged_steps(@release)}>
        <p
          :if={stage}
          class="px-4 pt-3 pb-1 text-[10px] font-semibold uppercase tracking-wider text-base-content/40"
        >
          {stage_label(stage)}
        </p>
        <ul class="divide-y divide-base-content/5">
          <li
            :for={step <- steps}
            id={"release-step-#{step.id}"}
            class="flex items-start gap-3 px-4 py-2.5"
          >
            <% {icon, icon_class} = step_icon(step.status) %>
            <.icon name={icon} class={["size-4 mt-0.5 shrink-0", icon_class]} />
            <div class="min-w-0">
              <p class="text-sm text-base-content">
                {humanize_step(step.type)}
                <% subject = step_subject(step, @release, @subjects) %>
                <span :if={subject} class="font-medium text-base-content/70 break-all">
                  — {subject}
                </span>
                <span class="text-xs text-base-content/40">· {format_status(step.status)}</span>
              </p>
              <p
                :if={step.reason_message}
                class={["text-xs mt-0.5 break-words", reason_classes(step.reason_type)]}
              >
                {step.reason_message}
              </p>
            </div>
          </li>
        </ul>
      </div>
    </div>
    """
  end
end
