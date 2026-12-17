defmodule HomelabWeb.CatalogStubSource do
  @moduledoc """
  A curated catalog source for Catalog page tests that lists no apps, so the page has a
  source configured and nothing loaded from it.
  """
  @behaviour Homelab.Behaviours.ApplicationCatalog

  @impl true
  def driver_id, do: "stub_source"

  @impl true
  def display_name, do: "Stub Source"

  @impl true
  def description, do: "Catalog source stub for Catalog page tests"

  @impl true
  def browse(_opts), do: {:ok, []}

  @impl true
  def search(_query, _opts), do: {:ok, []}
end
