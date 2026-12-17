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
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">Registries</h2>
      <.form
        for={%{}}
        id="settings-form"
        phx-change="settings_change"
        phx-submit="save_settings"
        class="space-y-4"
      >
        <%!-- GHCR --%>
        <div id="registry-ghcr" class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">GitHub Container Registry</h3>
          <div class="space-y-4">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">
                GitHub username
              </label>
              <input
                type="text"
                name="registry[ghcr_username]"
                value={@ghcr_username}
                placeholder="austinkregel"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">GitHub PAT</label>
              <input
                id="registry-ghcr-token"
                type="password"
                name="registry[ghcr_token]"
                phx-update="ignore"
                placeholder={if(@ghcr_token_set?, do: "••••••••", else: "Enter token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div class="flex gap-3">
              <button
                type="button"
                class="px-4 py-2 rounded-lg text-sm font-medium text-base-content/60 hover:bg-base-content/5 cursor-pointer"
              >
                Test
              </button>
            </div>
          </div>
        </div>

        <%!-- ECR --%>
        <div id="registry-ecr" class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">AWS ECR</h3>
          <div class="space-y-4">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Access Key</label>
              <input
                id="registry-ecr-access-key"
                type="text"
                name="registry[ecr_access_key]"
                phx-update="ignore"
                placeholder={if(@ecr_configured?, do: "••••••••", else: "AWS Access Key")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Secret Key</label>
              <input
                id="registry-ecr-secret-key"
                type="password"
                name="registry[ecr_secret_key]"
                phx-update="ignore"
                placeholder="AWS Secret Key"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Region</label>
              <input
                id="registry-ecr-region"
                type="text"
                name="registry[ecr_region]"
                phx-update="ignore"
                placeholder="us-east-1"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div class="flex gap-3">
              <button
                type="button"
                class="px-4 py-2 rounded-lg text-sm font-medium text-base-content/60 hover:bg-base-content/5 cursor-pointer"
              >
                Test
              </button>
            </div>
          </div>
        </div>

        <%!-- Docker Hub --%>
        <div id="registry-dockerhub" class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">Docker Hub</h3>
          <div class="space-y-4">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Token</label>
              <input
                id="registry-dockerhub-token"
                type="password"
                name="registry[docker_hub_token]"
                phx-update="ignore"
                placeholder={if(@docker_hub_token_set?, do: "••••••••", else: "Docker Hub token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div class="flex gap-3">
              <button
                type="button"
                class="px-4 py-2 rounded-lg text-sm font-medium text-base-content/60 hover:bg-base-content/5 cursor-pointer"
              >
                Test
              </button>
            </div>
          </div>
        </div>
      </.form>
    </div>
    """
  end
end
