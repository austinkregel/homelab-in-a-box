defmodule HomelabWeb.CatalogStubRegistry do
  @moduledoc """
  A container registry for Catalog page tests: searching "redis" finds two images, any
  other query finds none, and nothing leaves the test process.
  """
  @behaviour Homelab.Behaviours.ContainerRegistry

  alias Homelab.Catalog.CatalogEntry

  @impl true
  def driver_id, do: "stub_registry"

  @impl true
  def display_name, do: "Stub Registry"

  @impl true
  def description, do: "Registry stub for Catalog page tests"

  @impl true
  def capabilities, do: [:search]

  @impl true
  def search("redis", _opts) do
    {:ok,
     [
       %CatalogEntry{
         name: "Redis",
         source: "stub_registry",
         full_ref: "redis:latest",
         namespace: "library",
         description: "In-memory data store",
         stars: 1000,
         pulls: 5000
       },
       %CatalogEntry{
         name: "redis-exporter",
         source: "stub_registry",
         full_ref: "redis-exporter:latest"
       }
     ]}
  end

  def search(_query, _opts), do: {:ok, []}

  @impl true
  def full_image_ref(name, tag), do: "#{name}:#{tag}"

  @impl true
  def pull_auth_config, do: {:error, :not_configured}

  @impl true
  def configured?, do: true
end
