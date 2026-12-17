defmodule Homelab.Catalog.MetadataEnricherCrashTest do
  @moduledoc """
  An enricher that crashes makes `enrich/2` raise in its caller, where the caller can
  handle it, instead of killing the caller with an exit signal from a linked task.
  """
  # The inspector's answer is staged in the application env.
  use ExUnit.Case, async: false

  alias Homelab.Catalog.CatalogEntry
  alias Homelab.Catalog.MetadataEnricher

  setup do
    on_exit(fn -> Application.delete_env(:homelab, :image_inspector_result) end)
  end

  test "an inspector that raises makes enrich raise in the caller" do
    Application.put_env(:homelab, :image_inspector_result, fn ->
      raise "registry answered 500"
    end)

    entry = %CatalogEntry{name: "crashing-inspector", source: "test", full_ref: "crash/app:1"}

    assert_raise RuntimeError, "registry answered 500", fn ->
      MetadataEnricher.enrich(entry)
    end
  end

  test "an inspector that exits makes enrich exit in the caller with its reason" do
    Application.put_env(:homelab, :image_inspector_result, fn -> exit(:registry_gone) end)

    entry = %CatalogEntry{name: "exiting-inspector", source: "test", full_ref: "crash/app:1"}

    assert catch_exit(MetadataEnricher.enrich(entry)) == :registry_gone
  end
end
