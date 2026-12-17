defmodule HomelabWeb.SettingsLive.RegistriesSection do
  @moduledoc """
  The Registries section of Settings: credentials for pulling from GitHub Container
  Registry, AWS ECR and Docker Hub.
  """
  use HomelabWeb, :html

  attr :ghcr_username, :string, required: true
  attr :ghcr_token_set?, :boolean, required: true
  attr :ecr_configured?, :boolean, required: true
  attr :docker_hub_token_set?, :boolean, required: true

  def section(assigns) do
    ~H"""
    <.form
      for={%{}}
      id="settings-form"
      phx-change="settings_change"
      phx-submit="save_settings"
      class="hl-settings"
    >
      <.settings_group
        id="registry-ghcr"
        title="GitHub Container Registry"
        description={if(@ghcr_token_set?, do: "Token saved", else: "Not configured")}
      >
        <.setting_row label="GitHub username">
          <input
            id="registry-ghcr-username"
            type="text"
            name="registry[ghcr_username]"
            value={@ghcr_username}
            placeholder="your-github-user"
            aria-label="GitHub username"
            class="hl-input"
          />
        </.setting_row>
        <.setting_row label="GitHub PAT">
          <input
            id="registry-ghcr-token"
            type="password"
            name="registry[ghcr_token]"
            phx-update="ignore"
            placeholder={if(@ghcr_token_set?, do: "••••••••", else: "Enter token")}
            aria-label="GitHub PAT"
            class="hl-input"
          />
        </.setting_row>
      </.settings_group>

      <.settings_group
        id="registry-ecr"
        title="AWS ECR"
        description={if(@ecr_configured?, do: "Access key saved", else: "Not configured")}
      >
        <.setting_row label="Access key">
          <input
            id="registry-ecr-access-key"
            type="text"
            name="registry[ecr_access_key]"
            phx-update="ignore"
            placeholder={if(@ecr_configured?, do: "••••••••", else: "AWS Access Key")}
            aria-label="Access key"
            class="hl-input hl-mono"
          />
        </.setting_row>
        <.setting_row label="Secret key">
          <input
            id="registry-ecr-secret-key"
            type="password"
            name="registry[ecr_secret_key]"
            phx-update="ignore"
            placeholder="AWS Secret Key"
            aria-label="Secret key"
            class="hl-input"
          />
        </.setting_row>
        <.setting_row label="Region">
          <input
            id="registry-ecr-region"
            type="text"
            name="registry[ecr_region]"
            phx-update="ignore"
            placeholder="us-east-1"
            aria-label="Region"
            class="hl-input hl-mono"
          />
        </.setting_row>
      </.settings_group>

      <.settings_group
        id="registry-dockerhub"
        title="Docker Hub"
        description={if(@docker_hub_token_set?, do: "Token saved", else: "Not configured")}
      >
        <.setting_row label="Token">
          <input
            id="registry-dockerhub-token"
            type="password"
            name="registry[docker_hub_token]"
            phx-update="ignore"
            placeholder={if(@docker_hub_token_set?, do: "••••••••", else: "Docker Hub token")}
            aria-label="Token"
            class="hl-input"
          />
        </.setting_row>
      </.settings_group>
    </.form>
    """
  end
end
