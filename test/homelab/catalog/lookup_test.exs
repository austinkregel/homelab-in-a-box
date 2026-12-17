defmodule Homelab.Catalog.LookupTest do
  @moduledoc """
  `Lookup` keeps each source's answer apart: entries from the sources that answered,
  and a named failure, with its reason, for every source that did not.
  """
  use ExUnit.Case, async: false

  alias Homelab.Catalog.CatalogEntry
  alias Homelab.Catalog.Lookup
  alias HomelabWeb.CatalogStubRegistry
  alias HomelabWeb.StagedRegistry

  setup do
    on_exit(fn -> Application.delete_env(:homelab, :staged_registry) end)
  end

  defp stage(result), do: Application.put_env(:homelab, :staged_registry, result)

  test "lists the entries of the sources that answered, in source order" do
    stage({:ok, [%CatalogEntry{name: "Valkey", source: "staged_registry"}]})

    results = Lookup.search([StagedRegistry, CatalogStubRegistry], "redis")

    assert Enum.map(Lookup.entries(results), & &1.name) == ["Valkey", "Redis", "redis-exporter"]
    assert Lookup.failures(results) == []
  end

  test "names a source that answered with an error, with the reason as Elixir writes it" do
    stage({:error, {:http_error, 429}})

    results = Lookup.search([StagedRegistry, CatalogStubRegistry], "redis")

    assert Lookup.failures(results) == [
             %{source: "Staged Registry", reason: "{:http_error, 429}"}
           ]

    assert Enum.map(Lookup.entries(results), & &1.name) == ["Redis", "redis-exporter"]
  end

  test "names a source that raised, with the exception" do
    stage({:raise, "rate limited by the registry"})

    assert [%{source: "Staged Registry", reason: reason}] =
             [StagedRegistry] |> Lookup.search("redis") |> Lookup.failures()

    assert reason =~ "RuntimeError"
    assert reason =~ "rate limited by the registry"
  end

  test "names a source that answered something else" do
    stage({:ok, "not a list"})

    assert [%{source: "Staged Registry", reason: reason}] =
             [StagedRegistry] |> Lookup.search("redis") |> Lookup.failures()

    assert reason == ~s({:unexpected_answer, {:ok, "not a list"}})
  end
end
