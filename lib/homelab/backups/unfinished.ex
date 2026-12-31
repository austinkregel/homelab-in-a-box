defmodule Homelab.Backups.Unfinished do
  @moduledoc """
  What a run has begun to write at the destination, and has not finished.

  A run that dies cannot take its own archive away. So where it writes is noted on its row
  (a `Homelab.Backups.BackupJob` or a `Homelab.Backups.Instance.Backup`) before it writes
  anything, and is there until the run has completed or what it wrote has been removed.

  That is tried when the run fails, and before each later run for as long as it did not
  work. The destination may be another one by then, and HIAB has the credentials of the one
  it has now, so what is at the other stays noted until that is chosen again. So does what
  is on a disk that is not mounted.
  """

  import Ecto.Query

  alias Homelab.Backups.Destination
  alias Homelab.Backups.TargetConfig
  alias Homelab.Repo
  alias Homelab.Services.ActivityLog

  @doc "Notes that the run is about to write `keys`. They are removed in that order."
  @spec note(Ecto.Schema.t(), module(), map(), [String.t()]) :: :ok
  def note(run, target, config, keys) do
    set(run, %{"kind" => target.kind(), "place" => TargetConfig.place(config), "keys" => keys})
  end

  @doc "Removes what the run left, if it left anything."
  @spec discard(Ecto.Schema.t()) :: :ok
  def discard(%schema{id: id}) do
    case Repo.get(schema, id) do
      %{unfinished: %{} = unfinished} = run -> discard(run, unfinished)
      _nothing_or_deleted -> :ok
    end
  end

  @doc "`discard/1` for every failed run in `schema`."
  @spec discard_left(module()) :: :ok
  def discard_left(schema) do
    schema
    |> where([r], r.status == :failed and not is_nil(r.unfinished))
    |> Repo.all()
    |> Enum.each(&discard(&1, &1.unfinished))
  end

  defp discard(run, %{"kind" => kind, "place" => place, "keys" => keys}) do
    with {:ok, target, config} <- Destination.current(),
         true <- {target.kind(), TargetConfig.place(config)} == {kind, place} do
      case remove(target, config, keys) do
        :ok -> set(run, nil)
        {:error, reason} -> report(place, hd(keys), reason)
      end
    else
      _another_destination -> :ok
    end
  end

  defp remove(target, config, keys) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case target.discard(config, key) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp report(place, key, reason) do
    ActivityLog.error(
      "backups",
      "An unfinished backup could not be removed from #{place}. The next backup tries again.",
      %{key: key, reason: inspect(reason)}
    )

    :ok
  end

  defp set(%schema{id: id}, unfinished) do
    {_count, _} = schema |> where(id: ^id) |> Repo.update_all(set: [unfinished: unfinished])
    :ok
  end
end
