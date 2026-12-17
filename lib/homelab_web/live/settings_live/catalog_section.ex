defmodule HomelabWeb.SettingsLive.CatalogSection do
  @moduledoc """
  The Catalog section of Settings: which catalog sources appear in the Workbench.
  """
  use HomelabWeb, :html

  attr :all_catalogs, :list, required: true, doc: "`%{id:, name:, description:}` per source"
  attr :enabled_catalogs, :list, required: true, doc: "ids of the enabled sources"

  def section(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-1">Catalog</h2>
      <p class="text-xs text-base-content/60 mb-4">
        Choose which catalog sources appear in the Workbench. Nothing is forced on you —
        enable only what you want. It's your server.
      </p>
      <div class="space-y-3">
        <label
          :for={catalog <- @all_catalogs}
          class="flex items-start gap-3 rounded-lg border border-base-content/[0.08] p-3 cursor-pointer"
        >
          <input
            type="checkbox"
            checked={catalog.id in @enabled_catalogs}
            phx-click="toggle_catalog"
            phx-value-id={catalog.id}
            class="mt-1"
          />
          <span class="text-xs">
            <span class="font-semibold text-base-content">{catalog.name}</span>
            <span class="block text-base-content/60">{catalog.description}</span>
          </span>
        </label>
      </div>
    </div>
    """
  end
end
