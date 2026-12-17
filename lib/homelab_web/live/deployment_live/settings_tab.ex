defmodule HomelabWeb.DeploymentLive.SettingsTab do
  @moduledoc """
  The Settings tab of a deployment: the whole configuration the container runs with,
  read back in one view and edited in one form.
  """
  use HomelabWeb, :html

  alias HomelabWeb.DeploymentSettings

  attr :admin?, :boolean,
    required: true,
    doc: "whether the viewer may edit the configuration or delete the deployment"

  attr :deployment, :map, required: true
  attr :settings_edit_mode, :boolean, required: true
  attr :settings_form, :any, required: true
  attr :settings_base, :any, required: true
  attr :settings_review, :any, required: true
  attr :netns_candidates, :list, required: true

  attr :gpu_advertised_kinds, :any,
    required: true,
    doc: "see `HomelabWeb.DeploymentSettings.settings_tab/1`'s `gpu_kinds`"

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
    <div id="settings-tab" class="flex flex-col gap-6">
      <.page_header id="settings-header" title="Settings">
        <:fact class="hl-mono">{@settings_base.image}</:fact>
        <:actions :if={@admin?}>
          <%!-- Ends editing whether or not anything changed: the save bar, and its
                Discard, only appear once something has. --%>
          <button
            :if={@settings_edit_mode}
            id="settings-cancel"
            type="button"
            phx-click="cancel_settings_edit"
            class="hl-btn hl-btn-secondary"
          >
            Cancel
          </button>
          <button
            :if={!@settings_edit_mode}
            id="settings-edit"
            type="button"
            phx-click="start_settings_edit"
            class="hl-btn hl-btn-primary hl-btn-lifted"
          >
            <.icon name="hero-pencil-square" class="hl-icon size-4" />Edit configuration
          </button>
        </:actions>
      </.page_header>

      <DeploymentSettings.settings_tab
        admin?={@admin?}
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
