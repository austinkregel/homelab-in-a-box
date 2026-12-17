defmodule HomelabWeb.SettingsLive.CatalogSection do
  @moduledoc """
  The Catalog section of Settings: which catalog sources appear in the Workbench. Each
  switch saves as soon as it is flipped.
  """
  use HomelabWeb, :html

  attr :all_catalogs, :list, required: true, doc: "`%{id:, name:, description:}` per source"
  attr :enabled_catalogs, :list, required: true, doc: "ids of the enabled sources"

  def section(assigns) do
    assigns =
      assign(
        assigns,
        :enabled_count,
        Enum.count(assigns.all_catalogs, &(&1.id in assigns.enabled_catalogs))
      )

    ~H"""
    <div class="hl-settings">
      <.settings_group
        id="catalog-sources"
        title="Catalog sources"
        description={"Enabled sources appear in the Workbench · #{@enabled_count} of #{length(@all_catalogs)} enabled"}
      >
        <.setting_row
          :for={catalog <- @all_catalogs}
          id={"catalog-source-#{catalog.id}"}
          label={catalog.name}
          help={catalog.description}
        >
          <.switch
            id={"catalog-toggle-#{catalog.id}"}
            checked={catalog.id in @enabled_catalogs}
            label={catalog.name}
            phx-click="toggle_catalog"
            phx-value-id={catalog.id}
          />
        </.setting_row>
      </.settings_group>
    </div>
    """
  end
end
