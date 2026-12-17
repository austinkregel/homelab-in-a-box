defmodule Homelab.Catalog.Lookup do
  @moduledoc """
  Asks several catalog sources or container registries at once and keeps each one's
  answer apart, so a page can list what came back and name every source that failed.

  `browse/1` and `search/2` answer one `{source, {:ok, entries} | {:error, reason}}` per
  source, in the order given. A source that raises or exits answers with the formatted
  exception as its reason, so the others still answer, and one that answers anything
  else fails with `{:unexpected_answer, answer}`. Both block until every source has
  answered; pages run them in `start_async/3`.
  """

  @doc "Every source's `browse([])`."
  def browse(sources), do: ask(sources, & &1.browse([]))

  @doc "Every registry's `search(query, [])`."
  def search(registries, query), do: ask(registries, & &1.search(query, []))

  @doc "The entries of every source that answered, in source order."
  def entries(results), do: for({_source, {:ok, list}} <- results, entry <- list, do: entry)

  @doc """
  One `%{source: display_name, reason: text}` per source that failed. A reason that is
  not already text is shown as Elixir writes it (`:unreachable`, `{:http_error, 429}`).
  """
  def failures(results) do
    for {source, {:error, reason}} <- results,
        do: %{source: source.display_name(), reason: reason_text(reason)}
  end

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  defp ask(sources, request) do
    sources
    |> Task.async_stream(fn source -> {source, answer(source, request)} end,
      max_concurrency: 4,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp answer(source, request) do
    case request.(source) do
      {:ok, entries} when is_list(entries) -> {:ok, entries}
      {:error, _reason} = error -> error
      other -> {:error, {:unexpected_answer, other}}
    end
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason, __STACKTRACE__)}
  end
end
