defmodule Homelab.Catalog.MetadataEnricher do
  @moduledoc """
  Orchestrates on-demand metadata enrichment for catalog entries by running
  the Docker Registry image inspector and GitHub repo scanner concurrently,
  then merging results with priority ordering.

  Results an enricher actually produced are cached in :persistent_term so repeated
  views are instant.

  Which enricher modules run is read from the application env, so tests that merely
  mount a page get a stub instead of a live registry connection. The enrichers
  themselves are unaffected and are still tested directly.
  """

  require Logger

  alias Homelab.Catalog.CatalogEntry
  alias Homelab.Catalog.Enrichers.{ImageInspector, RepoScanner}

  @spec enrich(CatalogEntry.t(), keyword()) :: {:ok, CatalogEntry.t()}
  def enrich(%CatalogEntry{} = entry, opts \\ []) do
    cache_key = {:enrichment, entry.source, entry.name}

    case :persistent_term.get(cache_key, nil) do
      nil ->
        {enriched, enriched?} = do_enrich(entry, opts)

        # Only an answer an enricher actually produced is worth keeping.
        # :persistent_term is VM-global and never expires, so caching a failure
        # would pin the empty answer for the life of the node: a registry that was
        # unreachable for one second would leave the entry permanently
        # metadata-less, with no way to retry short of a restart.
        if enriched?, do: :persistent_term.put(cache_key, enriched)

        {:ok, enriched}

      cached ->
        {:ok, cached}
    end
  end

  defp do_enrich(entry, opts) do
    Logger.info("[MetadataEnricher] Enriching #{entry.name} (#{entry.full_ref})")
    {result, enriched?} = run_enrichment(entry, opts)

    env_count = map_size(result.default_env) + length(result.required_env)
    port_count = length(result.required_ports)
    vol_count = length(result.required_volumes)

    Logger.info(
      "[MetadataEnricher] #{entry.name}: #{env_count} env vars, #{port_count} ports, #{vol_count} volumes"
    )

    {result, enriched?}
  end

  defp run_enrichment(entry, opts) do
    progress_pid = Keyword.get(opts, :progress)

    notify_progress(progress_pid, "inspecting")

    image_task =
      if entry.full_ref && entry.full_ref != "" do
        inspector = image_inspector()
        start_enricher(fn -> inspector.inspect(entry.full_ref) end)
      else
        nil
      end

    image_result = await_task(image_task)

    project_url =
      cond do
        entry.project_url && entry.project_url != "" ->
          entry.project_url

        image_result ->
          labels = image_result[:labels] || %{}
          labels["org.opencontainers.image.source"] || labels["org.opencontainers.image.url"]

        true ->
          nil
      end

    notify_progress(progress_pid, "scanning")

    repo_task =
      if project_url && project_url != "" do
        scanner = repo_scanner()
        start_enricher(fn -> scanner.scan(project_url) end)
      else
        nil
      end

    repo_result = await_task(repo_task)

    notify_progress(progress_pid, "merging")

    {merge_into_entry(entry, image_result, repo_result), any_result?(image_result, repo_result)}
  end

  defp any_result?(nil, nil), do: false
  defp any_result?(_image_result, _repo_result), do: true

  defp image_inspector, do: Application.get_env(:homelab, :image_inspector, ImageInspector)
  defp repo_scanner, do: Application.get_env(:homelab, :repo_scanner, RepoScanner)

  defp notify_progress(nil, _stage), do: :ok
  defp notify_progress(pid, stage), do: send(pid, {:enrichment_progress, stage})

  # Each enricher runs in a task linked to the caller, so it ends when the caller does.
  # A crash inside it would reach the caller as an exit signal, which kills the caller
  # without its own try/catch ever seeing it. So the task hands its crash back as a
  # value and `await_task/1` raises it again in the caller, where the caller can
  # handle it.
  defp start_enricher(fun) do
    Task.async(fn ->
      try do
        {:returned, fun.()}
      catch
        kind, reason -> {:crashed, kind, reason, __STACKTRACE__}
      end
    end)
  end

  defp await_task(nil), do: nil

  defp await_task(task) do
    case Task.yield(task, 20_000) do
      {:ok, {:returned, {:ok, result}}} ->
        result

      {:ok, {:returned, {:error, reason}}} ->
        Logger.debug("[MetadataEnricher] Enricher failed: #{inspect(reason)}")
        nil

      {:ok, {:crashed, kind, reason, stacktrace}} ->
        :erlang.raise(kind, reason, stacktrace)

      nil ->
        Task.shutdown(task, :brutal_kill)
        Logger.debug("[MetadataEnricher] Enricher timed out")
        nil
    end
  end

  defp merge_into_entry(%CatalogEntry{} = entry, image_result, repo_result) do
    enriched_ports =
      pick_first_nonempty([
        repo_result && repo_result[:ports],
        image_result && image_result[:ports]
      ])

    enriched_volumes =
      pick_first_nonempty([
        repo_result && repo_result[:volumes],
        image_result && image_result[:volumes]
      ])

    env_vars = merge_env(image_result, repo_result)
    {enriched_default_env, enriched_required_env} = partition_env(env_vars)

    setup_url = entry.setup_url || (repo_result && repo_result[:setup_url])

    merged_ports = merge_lists_by_key(entry.required_ports, enriched_ports, "internal")
    merged_volumes = merge_lists_by_key(entry.required_volumes, enriched_volumes, "path")

    merged_default_env = Map.merge(enriched_default_env, entry.default_env)

    existing_env_keys = MapSet.new(Map.keys(entry.default_env) ++ entry.required_env)

    merged_required_env =
      (entry.required_env ++
         Enum.reject(enriched_required_env, &MapSet.member?(existing_env_keys, &1)))
      |> Enum.uniq()

    %CatalogEntry{
      entry
      | required_ports: merged_ports,
        required_volumes: merged_volumes,
        default_env: merged_default_env,
        required_env: merged_required_env,
        setup_url: setup_url
    }
  end

  defp merge_lists_by_key(existing, enriched, key) do
    existing_keys = MapSet.new(existing, fn item -> item[key] end)
    new_items = Enum.reject(enriched, fn item -> MapSet.member?(existing_keys, item[key]) end)
    existing ++ new_items
  end

  defp pick_first_nonempty(sources) do
    Enum.find(sources, [], fn
      list when is_list(list) and length(list) > 0 -> true
      _ -> false
    end)
  end

  defp merge_env(image_result, repo_result) do
    image_env = if image_result, do: image_result[:env] || [], else: []
    repo_env = if repo_result, do: repo_result[:env] || [], else: []

    seen = MapSet.new(repo_env, fn %{"key" => k} -> k end)

    unique_image =
      Enum.reject(image_env, fn %{"key" => k} -> MapSet.member?(seen, k) end)

    repo_env ++ unique_image
  end

  defp partition_env(env_vars) do
    default_env =
      env_vars
      |> Enum.filter(fn %{"value" => v} -> v != "" end)
      |> Enum.map(fn %{"key" => k, "value" => v} -> {k, v} end)
      |> Map.new()

    required_env =
      env_vars
      |> Enum.filter(fn %{"value" => v} -> v == "" end)
      |> Enum.map(fn %{"key" => k} -> k end)

    {default_env, required_env}
  end
end
