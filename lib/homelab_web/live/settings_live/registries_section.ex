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
      <div class="space-y-4">
        <%!-- GHCR --%>
        <div class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">GitHub Container Registry</h3>
          <.form
            for={%{"registry" => "ghcr", "ghcr_token" => ""}}
            id="registry-ghcr-form"
            phx-submit="save_registry"
            class="space-y-4"
          >
            <input type="hidden" name="registry[registry]" value="ghcr" />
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
                type="password"
                name="registry[ghcr_token]"
                placeholder={if(@ghcr_token_set?, do: "••••••••", else: "Enter token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div class="flex gap-3">
              <.button
                type="submit"
                label="Save"
                class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
              />
              <button
                type="button"
                class="px-4 py-2 rounded-lg text-sm font-medium text-base-content/60 hover:bg-base-content/5 cursor-pointer"
              >
                Test
              </button>
            </div>
          </.form>
        </div>

        <%!-- ECR --%>
        <div class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">AWS ECR</h3>
          <.form
            for={%{"registry" => "ecr"}}
            id="registry-ecr-form"
            phx-submit="save_registry"
            class="space-y-4"
          >
            <input type="hidden" name="registry[registry]" value="ecr" />
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Access Key</label>
              <input
                type="text"
                name="registry[ecr_access_key]"
                placeholder={if(@ecr_configured?, do: "••••••••", else: "AWS Access Key")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Secret Key</label>
              <input
                type="password"
                name="registry[ecr_secret_key]"
                placeholder="AWS Secret Key"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Region</label>
              <input
                type="text"
                name="registry[ecr_region]"
                placeholder="us-east-1"
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div class="flex gap-3">
              <.button
                type="submit"
                label="Save"
                class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
              />
              <button
                type="button"
                class="px-4 py-2 rounded-lg text-sm font-medium text-base-content/60 hover:bg-base-content/5 cursor-pointer"
              >
                Test
              </button>
            </div>
          </.form>
        </div>

        <%!-- Docker Hub --%>
        <div class="rounded-lg border border-base-content/[0.06] p-4">
          <h3 class="text-sm font-semibold text-base-content mb-4">Docker Hub</h3>
          <.form
            for={%{"registry" => "docker_hub"}}
            id="registry-dockerhub-form"
            phx-submit="save_registry"
            class="space-y-4"
          >
            <input type="hidden" name="registry[registry]" value="docker_hub" />
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1.5">Token</label>
              <input
                type="password"
                name="registry[docker_hub_token]"
                placeholder={if(@docker_hub_token_set?, do: "••••••••", else: "Docker Hub token")}
                class="w-full rounded-lg bg-base-200 border-0 text-sm text-base-content py-2.5 px-3 focus:ring-2 focus:ring-primary/50"
              />
            </div>
            <div class="flex gap-3">
              <.button
                type="submit"
                label="Save"
                class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium cursor-pointer"
              />
              <button
                type="button"
                class="px-4 py-2 rounded-lg text-sm font-medium text-base-content/60 hover:bg-base-content/5 cursor-pointer"
              >
                Test
              </button>
            </div>
          </.form>
        </div>
      </div>
    </div>
    """
  end
end
