defmodule Homelab.Catalog.Enrichers.ImageInspectorStub do
  @moduledoc """
  Stands in for `Homelab.Catalog.Enrichers.ImageInspector` in tests, so mounting the
  catalog or the deploy wizard does not open a real connection to registry-1.docker.io
  or ghcr.io.

  Both LiveViews inspect the image in a `start_async` task of their own: the catalog
  when an entry is selected, the wizard when an app is picked or a `template_id` is
  loaded from the URL. The catalog's fixtures name plausible-looking images
  (`testapp:latest`), so without this every such selection reaches the internet: slow
  when it times out, and noisy in the log either way.

  The seam sits at `Homelab.Catalog.MetadataEnricher`, the caller, rather than inside
  the inspector — `ImageInspectorTest` still drives the real module against Bypass.

  The default answer is "no metadata", which is what a page-mounting test wants: the
  entry renders with exactly the fields its fixture declared. Tests that want a
  specific result stage it in the application env, and must therefore be `async: false`
  — the inspector runs in a task, which does not inherit the caller's process
  dictionary.

  A staged zero-arity function is called in place of a staged result, for tests that
  need the inspection to block, report which process runs it, or crash.
  """

  def inspect(full_ref) when is_binary(full_ref) do
    case Application.get_env(:homelab, :image_inspector_result, {:error, :stubbed}) do
      staged when is_function(staged, 0) -> staged.()
      result -> result
    end
  end

  @doc "The shape a successful inspection returns, for tests that stage one."
  def metadata(fields \\ %{}) do
    Map.merge(%{ports: [], volumes: [], env: [], labels: %{}}, fields)
  end
end
