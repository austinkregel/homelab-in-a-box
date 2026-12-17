defmodule HomelabWeb.CatalogStagedSource do
  @moduledoc """
  A curated catalog source for Catalog page tests whose `browse/1` answers what the test
  staged in the `:catalog_staged_source` app env. `browse/1` runs in a task the page
  starts, which does not inherit the test's process dictionary, so tests using it must
  be `async: false`.

    * `{:ok, entries}` or `{:error, reason}` is returned as it is.
    * `{:raise, message}` raises.
    * `{:hold, test_pid}` sends `{:catalog_browsing, source_pid}` to `test_pid` and waits
      for `:release`, then returns `{:ok, []}`. It stands in for a source that is slow to
      answer.
  """
  @behaviour Homelab.Behaviours.ApplicationCatalog

  @impl true
  def driver_id, do: "staged_source"

  @impl true
  def display_name, do: "Staged Source"

  @impl true
  def description, do: "Catalog source stub that answers what the test staged"

  @impl true
  def browse(_opts) do
    case Application.fetch_env!(:homelab, :catalog_staged_source) do
      {:hold, test_pid} ->
        send(test_pid, {:catalog_browsing, self()})

        receive do
          :release -> {:ok, []}
        end

      {:raise, message} ->
        raise message

      result ->
        result
    end
  end

  @impl true
  def search(_query, _opts), do: {:ok, []}
end
