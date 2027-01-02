defmodule HomelabWeb.DeploymentLive.ReleasesTab do
  @moduledoc """
  The Releases tab of a deployment: the latest release with its steps grouped by stage,
  the releases before it, and the re-run control. The releases are every one that deployed
  it; one that another app ran names that app and links to its Releases tab.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components

  alias Homelab.Deployments.Release
  alias Homelab.Deployments.ReleaseStep

  attr :admin?, :boolean, required: true, doc: "whether the viewer may re-run the deploy"
  attr :deployment, :map, required: true, doc: "the deployment the page is about"
  attr :releases, :list, required: true, doc: "the releases that deployed it, newest first"
  attr :step_subjects, :map, required: true

  def tab(assigns) do
    assigns =
      assign(assigns,
        current: List.first(assigns.releases),
        history: Enum.drop(assigns.releases, 1)
      )

    ~H"""
    <div id="releases-tab" class="space-y-8">
      <.page_header id="releases-header" title="Releases">
        <:fact :if={@current}>{header_fact(@current)}</:fact>
        <:actions :if={@admin?}>
          <.redeploy_button
            id="releases-redeploy"
            release={@current}
            size="h-9 px-4 text-sm"
            subjects={@step_subjects}
          />
        </:actions>
      </.page_header>

      <section :if={@current} id="releases-current">
        <.section_heading title={current_heading(@current)} />
        <.item_list>
          <.release_entry
            release={@current}
            run_by={run_by(@current, @deployment, @step_subjects)}
            subjects={@step_subjects}
            expanded
          />
        </.item_list>
      </section>

      <section :if={@history != []} id="releases-history">
        <.section_heading title="History" />
        <.item_list>
          <.release_entry
            :for={release <- @history}
            release={release}
            run_by={run_by(release, @deployment, @step_subjects)}
            subjects={@step_subjects}
            expanded={false}
          />
        </.item_list>
      </section>

      <.empty_state
        :if={is_nil(@current)}
        id="releases-empty"
        icon="hero-rocket-launch"
        title="No releases yet"
      >
        Each deploy, config change and adoption is listed here with its steps as it runs.
      </.empty_state>
    </div>
    """
  end

  # The release the page is about, stated the way it is: a succeeded release is what is
  # running now; anything else is named by its state.
  defp header_fact(%Release{status: :running} = release),
    do: "Running ##{release.id} since #{format_time(release.inserted_at)}"

  defp header_fact(%Release{} = release),
    do: "#{release_word(release.status)} ##{release.id} · #{format_time(release.inserted_at)}"

  defp current_heading(%Release{status: :running}), do: "Running now"

  defp current_heading(%Release{} = release) do
    if Release.terminal?(release), do: "Latest", else: "In progress"
  end

  defp format_time(datetime), do: Calendar.strftime(datetime, "%b %-d, %H:%M")

  # The other deployment whose release this is, or nil when it is the page's own.
  defp run_by(%Release{deployment_id: id}, %{id: id}, _subjects), do: nil
  defp run_by(%Release{deployment_id: id}, _deployment, subjects), do: Map.fetch!(subjects, id)

  # One release: its row, then its steps. The steps of the release the page is about are
  # open; earlier releases open theirs from the row's menu.
  attr :release, :map, required: true
  attr :run_by, :any, required: true, doc: "the other deployment that ran it, or nil"
  attr :subjects, :map, required: true
  attr :expanded, :boolean, required: true

  defp release_entry(assigns) do
    assigns = assign(assigns, :steps_id, "release-#{assigns.release.id}-steps")

    ~H"""
    <div id={"release-#{@release.id}"} class="border-t border-[color:var(--line)] first:border-t-0">
      <% {tone, icon} = release_tone(@release.status) %>
      <.list_item
        id={"release-#{@release.id}-row"}
        tone={tone}
        status={release_word(@release.status)}
        status_icon={icon}
        ident={"##{@release.id}"}
      >
        <:title>{release_kind(@release)}</:title>
        <:sub>
          <span :if={@run_by}>
            Run by
            <.link
              navigate={~p"/deployments/#{@run_by.id}?tab=releases"}
              class="font-medium text-[color:var(--primary-text)]"
            >
              {@run_by.app_template.name}
            </.link>
            ·
          </span>
          {release_sub(@release)}
        </:sub>
        <:meta>{format_time(@release.inserted_at)}</:meta>
        <:actions>
          <.overflow_menu
            id={"release-#{@release.id}-menu"}
            label={"Actions for release ##{@release.id}"}
            menu_label={"Release ##{@release.id}"}
          >
            <:item
              id={"release-#{@release.id}-toggle-steps"}
              icon="hero-document-text"
              on_click={JS.toggle(to: "##{@steps_id}")}
              aria-controls={@steps_id}
            >
              Steps
            </:item>
          </.overflow_menu>
        </:actions>
      </.list_item>

      <div
        id={@steps_id}
        class={["border-t border-[color:var(--line)] pb-2", !@expanded && "hidden"]}
      >
        <div :for={{stage, steps} <- staged_steps(@release)}>
          <p :if={stage} class="hl-caps px-4 pt-3 pb-1">{stage_label(stage)}</p>
          <ol class="hl-steps">
            <li
              :for={step <- steps}
              id={"release-step-#{step.id}"}
              class={["hl-step", step_class(step.status)]}
            >
              <span :if={step.status == :running} class="hl-spin">
                <.icon name="hero-arrow-path" class="hl-icon size-4" />
              </span>
              <.icon
                :if={step.status != :running}
                name={step_icon(step.status)}
                class={["hl-icon size-4", step_icon_tone(step.status)]}
              />
              <div class="hl-step-body">
                <div class="hl-step-line">
                  <span class="hl-step-title">{step_headline(step, @release, @subjects)}</span>
                  <span class="hl-subtle">{format_status(step.status)}</span>
                </div>
                <p
                  :if={step.reason_message}
                  class={["hl-step-note break-words", note_tone(step.reason_type)]}
                >
                  {step.reason_message}
                </p>
              </div>
            </li>
          </ol>
        </div>
      </div>
    </div>
    """
  end

  # What a release's state is called on its row, and the tone and icon it is drawn with.
  # `:running` is the saga having reached its goal, so its row reads as succeeded.
  defp release_word(:running), do: "Succeeded"
  defp release_word(status), do: format_status(status)

  defp release_tone(:running), do: {"success", nil}
  defp release_tone(:failed), do: {"error", nil}
  defp release_tone(:rollback_failed), do: {"error", nil}
  defp release_tone(:rolling_back), do: {"warning", nil}
  defp release_tone(:rolled_back), do: {"subtle", "hero-arrow-uturn-left-mini"}
  defp release_tone(:superseded), do: {"subtle", "hero-minus-circle-mini"}
  defp release_tone(_in_flight), do: {"info", "hero-arrow-path-mini"}

  # A release that stopped says why; one that did not says how many steps it planned.
  defp release_sub(%Release{error_message: message}) when is_binary(message) and message != "",
    do: message

  defp release_sub(%Release{} = release) do
    count = length(release.steps)
    steps = "#{count} #{if count == 1, do: "step", else: "steps"}"

    case release.lease_owner do
      nil -> steps
      owner -> "#{steps} · lease #{owner}"
    end
  end

  defp step_class(:completed), do: "hl-step-done"
  defp step_class(:running), do: "hl-step-running"
  defp step_class(:failed), do: "hl-step-failed"
  defp step_class(:skipped), do: "hl-step-skipped"
  defp step_class(:pending), do: "hl-step-pending"
  defp step_class(_compensation), do: nil

  defp step_icon(:completed), do: "hero-check-circle"
  defp step_icon(:failed), do: "hero-exclamation-circle"
  defp step_icon(:compensating), do: "hero-arrow-uturn-left"
  defp step_icon(:compensated), do: "hero-arrow-uturn-left"
  defp step_icon(:compensation_failed), do: "hero-arrow-uturn-left"
  defp step_icon(:skipped), do: "hero-minus-circle"
  defp step_icon(_pending), do: "hero-clock"

  # Done, failed, skipped and pending are coloured by their `hl-step-*` class; the
  # compensation states have none, so their icon carries the tone.
  defp step_icon_tone(:compensating), do: "hl-ink-warning"
  defp step_icon_tone(:compensated), do: "hl-ink-subtle"
  defp step_icon_tone(:compensation_failed), do: "hl-ink-error"
  defp step_icon_tone(_status), do: nil

  # A step's message is styled by what KIND of message it is: a failure, a condition
  # that did not hold, or a note from a step that succeeded anyway.
  defp note_tone("error"), do: "hl-ink-error"
  defp note_tone("note"), do: "hl-ink-warning"
  defp note_tone(_skipped), do: nil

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
  defp stage_label(:setup), do: "Setup"
  defp stage_label(:removal), do: "Removal"
  defp stage_label(:verification), do: "Verification"
  defp stage_label(_stage), do: "Steps"

  # What KIND of event this release was, which its steps cannot say: a config save and a
  # first deploy of an app with no companions plan an identical list. Only the planner
  # knew, so it writes `plan["kind"]` and this reads it back.
  #
  # Unlabelled means a plain deploy — every release planned before the kind was recorded,
  # plus `deploy_release/2` itself, which records none because it is the default thing a
  # release is.
  defp release_kind(%{plan: %{"kind" => "reconfigure"}}), do: "Config change"
  defp release_kind(%{plan: %{"kind" => "start"}}), do: "Start"
  defp release_kind(%{plan: %{"kind" => "adoption"}}), do: "Adoption"
  defp release_kind(%{plan: %{"kind" => "reclaim"}}), do: "Reclaim"
  defp release_kind(%{plan: %{"kind" => "replace"}}), do: "Replace"
  defp release_kind(%{plan: %{"kind" => "install"}}), do: "Install"
  defp release_kind(%{plan: %{"kind" => "route_move"}}), do: "Move to its own network"
  defp release_kind(_release), do: "Deploy"
end
