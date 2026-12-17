defmodule HomelabWeb.DeploymentLive.SettingsTab do
  @moduledoc """
  The Settings tab of a deployment: the whole configuration the container runs with,
  read back in one view and edited in one form.
  """
  use HomelabWeb, :html

  alias HomelabWeb.DeploymentSettings

  attr :deployment, :map, required: true
  attr :settings_edit_mode, :boolean, required: true
  attr :settings_form, :any, required: true
  attr :settings_base, :any, required: true
  attr :settings_review, :any, required: true
  attr :netns_candidates, :list, required: true
  attr :gpu_advertised_kinds, :list, required: true
  attr :available_tags, :any, required: true
  attr :show_prereleases, :boolean, required: true
  attr :netns_donor, :any, required: true
  attr :netns_children, :list, required: true
  attr :netns_donor_env, :map, required: true

  # One form over the whole configuration. It was three -- version, runtime, network --
  # each with its own Save button and its own container recreate, so an edit spanning two
  # of them went round twice and nothing could state the combined change.
  def tab(assigns) do
    ~H"""
    <div id="settings-tab" class="flex flex-col gap-4">
      <div class="flex items-center justify-between gap-3">
        <p class="text-xs text-base-content/40">
          {if @settings_edit_mode,
            do: "Changes are applied together, once, when you recreate.",
            else: "The configuration this container is running with."}
        </p>
        <button
          :if={!@settings_edit_mode}
          id="settings-edit"
          type="button"
          phx-click="start_settings_edit"
          class="px-3 py-1.5 rounded-lg bg-primary/10 text-primary text-sm font-medium hover:bg-primary/20 transition-colors cursor-pointer"
        >
          Edit configuration
        </button>
      </div>

      <DeploymentSettings.settings_tab
        form={@settings_form}
        base={@settings_base}
        deployment={@deployment}
        editing={@settings_edit_mode}
        netns_candidates={@netns_candidates}
        gpu_kinds={@gpu_advertised_kinds}
        available_tags={@available_tags}
        show_prereleases={@show_prereleases}
        review={@settings_review}
        netns_donor={@netns_donor}
        netns_children={@netns_children}
        netns_donor_env={@netns_donor_env}
      />
    </div>
    """
  end
end
