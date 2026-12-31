defmodule Homelab.Backups.Restore do
  @moduledoc """
  Puts a backup's files back into an app's volumes and folders.

  The archive is read through once and checked before the app is touched. Then, with the
  app stopped:

    1. everything in each folder is moved aside, into a folder of its own inside the same
       mount, so it costs no copying and nothing is deleted;
    2. the archive is streamed into the emptied folders;
    3. the number of files is held against what was backed up;
    4. the folders moved aside are deleted.

  Any failure before step 4 puts back what was moved aside. So does HIAB starting again
  after dying part way through: what to undo is on the `Homelab.Backups.Hold` before
  anything is moved, and `undo/2` can be run again from wherever it stopped.

  ## What is never touched

  A filesystem mounted inside a folder is not part of that folder's backup, and moving or
  deleting the directory it is mounted on would unmount it from the host. Those
  directories, and the ones above them, stay where they are throughout.

  A file that is mounted on its own cannot be replaced, only written to, so its contents
  are written in place, last.
  """

  alias Homelab.Backups.{Archive, Contents, Hold, ReadError}
  alias Homelab.Docker.{Client, HelperContainer}

  @files "/hiab-files"
  @saved "/hiab-saved"
  @keep "/hiab-keep"

  @doc """
  Pairs each mount in an archive's manifest with the app's mount at the same path, as
  `plan` (`Contents.plan/2`) found it.
  """
  def match(%{"mounts" => [_ | _] = archived}, %{parts: parts, skipped: skipped}) do
    by_path = Map.new(parts, &{&1.path, &1})
    skipped = Map.new(skipped, &{&1.path, &1.reason})

    Enum.reduce_while(archived, {:ok, []}, fn %{"path" => path} = from, {:ok, acc} ->
      case pair(from, by_path[path], skipped[path]) do
        {:ok, pair} -> {:cont, {:ok, acc ++ [pair]}}
        error -> {:halt, error}
      end
    end)
  end

  def match(_manifest, _plan), do: {:error, :no_mounts_recorded}

  defp pair(%{"path" => path}, nil, nil), do: {:error, {:restore_mount_missing, path}}

  defp pair(%{"path" => path}, nil, reason),
    do: {:error, {:restore_mount_skipped, path, reason}}

  defp pair(%{"path" => path, "kind" => kind} = from, part, _skipped) do
    if to_string(part.kind) == kind,
      do: paired(part, from),
      else: {:error, {:restore_kind_changed, path, kind, to_string(part.kind)}}
  end

  # From here on a mount goes by its index in the archive, which is where the tar has it, and
  # which the scripts below are made with.
  defp paired(part, %{"index" => index, "entries" => entries})
       when is_integer(index) and index >= 0 do
    {:ok,
     %{
       "index" => index,
       "path" => part.path,
       "kind" => to_string(part.kind),
       "type" => part.type,
       "source" => part.source,
       "inside" => part.inside,
       "entries" => entries
     }}
  end

  defp paired(_part, _from), do: {:error, {:manifest_damaged, "mounts"}}

  @doc """
  Refuses when a running container that is not held can write to one of the folders:
  replacing files under it would corrupt what it is doing.
  """
  def check_not_in_use(pairs) do
    with {:ok, containers} <- running_containers(),
         {:ok, users} <- containers |> Enum.filter(&writes_to?(&1, pairs)) |> still_running() do
      if users == [],
        do: :ok,
        else: {:error, {:restore_in_use, Enum.map(users, &container_name/1)}}
    end
  end

  defp writes_to?(%{"Mounts" => mounts}, pairs),
    do: Enum.any?(mounts, fn mount -> Enum.any?(pairs, &shares?(mount, &1)) end)

  # The daemon's list can still have a container as running just after it answered that the
  # container is stopped, the app's own among them. Inspecting one reads its live state.
  defp still_running(containers) do
    Enum.reduce_while(containers, {:ok, []}, fn %{"Id" => id} = container, {:ok, running} ->
      case Client.get("/containers/#{id}/json") do
        {:ok, %{"State" => %{"Running" => true}}} -> {:cont, {:ok, running ++ [container]}}
        {:ok, %{"State" => %{"Running" => false}}} -> {:cont, {:ok, running}}
        {:ok, other} -> {:halt, {:error, {:unexpected_inspect_body, other}}}
        {:error, {:not_found, _}} -> {:cont, {:ok, running}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp running_containers do
    case Client.get("/containers/json") do
      {:ok, containers} when is_list(containers) -> {:ok, containers}
      {:ok, other} -> {:error, {:unexpected_containers_body, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp shares?(%{"RW" => false}, _pair), do: false

  defp shares?(%{"Type" => "volume", "Name" => name}, %{"type" => "volume", "source" => source}),
    do: name == source

  defp shares?(%{"Type" => "bind", "Source" => theirs}, %{"type" => "bind", "source" => ours}),
    do: Contents.within?(theirs, ours) or Contents.within?(ours, theirs)

  defp shares?(_mount, _pair), do: false

  defp container_name(%{"Names" => [name | _]}), do: String.trim_leading(name, "/")
  defp container_name(%{"Id" => id}), do: id

  @doc """
  Replaces the paired mounts' contents with the archive's. The hold's apps must be paused.
  On an error, everything is as it was.
  """
  @spec replace(Hold.t(), [map()], (-> {:ok, Enumerable.t()} | {:error, term()})) ::
          :ok | {:error, term()}
  def replace(%Hold{} = hold, pairs, read) do
    with {:ok, helper} <- HelperContainer.create(mounts(pairs), "restore"),
         :ok <- Hold.track_helper(hold, helper),
         record = %{
           "helper" => helper,
           "token" => ".hiab-restore-#{hold.id}",
           "pairs" => pairs,
           "committed" => false
         },
         :ok <- HelperContainer.put_files(helper, keep_files(pairs)),
         :ok <- Hold.put_restore(hold, record) do
      case write(record, read) do
        :ok ->
          :ok = Hold.put_restore(hold, %{record | "committed" => true})
          finish(record)

        {:error, reason} ->
          undo_failed(hold, record, reason)
      end
    end
  end

  defp undo_failed(hold, record, reason) do
    case undo(hold, record) do
      :ok -> {:error, reason}
      {:error, undo_reason} -> {:error, {:restore_not_undone, reason, undo_reason}}
    end
  end

  # A mounted file is mounted out of the archive's way, and its new contents land in the
  # helper's own filesystem at the path the tar has them.
  defp mounts(pairs) do
    Enum.flat_map(pairs, fn %{"index" => index, "inside" => inside} = pair ->
      %{"type" => type, "source" => source} = pair
      Contents.mounts_alone(%{type: type, source: source, inside: inside}, live(pair, index))
    end)
  end

  defp live(%{"kind" => "dir"}, index), do: "#{Contents.root()}/#{index}"
  defp live(%{"kind" => "file"}, index), do: "#{@files}/#{index}"

  defp keep_files(pairs) do
    for %{"kind" => "dir", "index" => index, "inside" => inside} <- pairs do
      {"#{String.trim_leading(@keep, "/")}/#{index}", Enum.map_join(inside, &(&1 <> "\n"))}
    end ++ [{"#{String.trim_leading(@keep, "/")}/none", ""}]
  end

  defp write(%{"helper" => helper, "pairs" => pairs} = record, read) do
    with {:ok, _} <- HelperContainer.run(helper, move_aside(record)),
         {:ok, chunks} <- read.(),
         :ok <- put(helper, chunks),
         {:ok, output} <- HelperContainer.run(helper, count(record)),
         :ok <- check_counts(output, pairs),
         {:ok, _} <- HelperContainer.run(helper, write_files(record)) do
      :ok
    end
  end

  # `ReadError` closes the connection part way through, so the daemon fails the upload too.
  defp put(helper, chunks) do
    Client.put_stream("/containers/#{helper}/archive?path=/", chunks)
  rescue
    error in ReadError -> {:error, error.reason}
  end

  defp check_counts(output, pairs) do
    counts =
      for line <- String.split(output, "\n", trim: true),
          [index, count] <- [String.split(line, " ", trim: true)],
          into: %{},
          do: {String.to_integer(index), String.to_integer(count)}

    Enum.find_value(pairs, :ok, fn %{"index" => index, "entries" => expected, "path" => path} ->
      if counts[index] != expected,
        do: {:error, {:restore_files_missed, path, expected, counts[index]}}
    end)
  end

  @doc """
  Puts back what a restore moved aside, or finishes deleting it when the restore was
  already complete. `record` is what `replace/3` left on the hold. Can be run again after
  stopping anywhere.
  """
  def undo(%Hold{}, %{"committed" => true} = record), do: finish(record)

  def undo(%Hold{}, %{"helper" => helper} = record) do
    with {:ok, _} <- HelperContainer.run(helper, put_back(record)), do: :ok
  end

  # -- scripts --

  # Files are moved by renaming, inside one filesystem. `$T.moving` holds a folder's
  # contents while some may still be in place; renaming it `$T.previous` says all are
  # aside. Putting back reads that: with `previous` what is in the folder is the
  # restore's and goes, and with `moving` it is the app's own and stays.
  #
  # `is_point` is a directory something is mounted on; `has_point` is one above such a
  # directory. Neither is ever moved or deleted.
  defp functions(token) do
    ~S"""
    set -eu
    T=TOKEN
    is_point() { grep -Fxq -- "$2" "KEEP/$1"; }
    has_point() {
      while IFS= read -r point; do
        case "$point" in "$2"/*) return 0 ;; esac
      done < "KEEP/$1"
      return 1
    }
    attributes() { chown "$(stat -c %u:%g "$1")" "$2"; chmod "$(stat -c %a "$1")" "$2"; }
    ours() { case "$1" in "$T.moving" | "$T.previous") return 0 ;; esac; return 1; }
    move() {
      local part="$1" from="$2" to="$3" above="$4" entry name
      for entry in "$from"/* "$from"/.[!.]* "$from"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        name="${entry##*/}"
        [ -z "$above" ] && ours "$name" && continue
        is_point "$part" "$above$name" && continue
        if has_point "$part" "$above$name"; then
          mkdir -p "$to/$name"
          attributes "$entry" "$to/$name"
          move "$part" "$entry" "$to/$name" "$above$name/"
        else
          mv "$entry" "$to/$name"
        fi
      done
    }
    clear() {
      local part="$1" from="$2" above="$3" entry name
      for entry in "$from"/* "$from"/.[!.]* "$from"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        name="${entry##*/}"
        [ -z "$above" ] && ours "$name" && continue
        is_point "$part" "$above$name" && continue
        if has_point "$part" "$above$name"; then
          clear "$part" "$entry" "$above$name/"
        else
          rm -rf "$entry"
        fi
      done
    }
    """
    |> String.replace("TOKEN", token)
    |> String.replace("KEEP", @keep)
  end

  defp move_aside(%{"token" => token} = record) do
    script(record, functions(token), fn index, folder ->
      """
      mkdir "#{folder}/$T.moving"
      attributes "#{folder}" "#{folder}/$T.moving"
      move #{index} "#{folder}" "#{folder}/$T.moving" ""
      mv "#{folder}/$T.moving" "#{folder}/$T.previous"
      """
    end)
  end

  defp put_back(%{"token" => token} = record) do
    files =
      for_files(record, fn index, file ->
        """
        if [ -f #{@saved}/#{index}.whole ]; then
          cat #{@saved}/#{index} > "#{file}"
          attributes #{@saved}/#{index} "#{file}"
        fi
        """
      end)

    script(record, functions(token) <> files, fn index, folder ->
      """
      if [ -d "#{folder}/$T.previous" ]; then
        clear #{index} "#{folder}" ""
        mv "#{folder}/$T.previous" "#{folder}/$T.moving"
      fi
      if [ -d "#{folder}/$T.moving" ]; then
        move #{index} "#{folder}/$T.moving" "#{folder}" ""
        attributes "#{folder}/$T.moving" "#{folder}"
        rm -rf "#{folder}/$T.moving"
      fi
      """
    end)
  end

  defp count(%{"token" => token, "pairs" => pairs}) do
    "set -euo pipefail\n" <>
      Enum.map_join(pairs, "\n", fn %{"index" => index} ->
        at = "#{Contents.root()}/#{index}"

        ~s(echo "#{index} $(find #{at} -path "#{at}/#{token}.previous" -prune -o ! -type s -print0 | tr -dc '\\000' | wc -c\)")
      end) <> "\n"
  end

  defp write_files(%{"token" => token} = record) do
    functions(token) <>
      "mkdir -p #{@saved}\n" <>
      for_files(record, fn index, file ->
        """
        cat "#{file}" > #{@saved}/#{index}
        attributes "#{file}" #{@saved}/#{index}
        touch #{@saved}/#{index}.whole
        cat #{Contents.root()}/#{index} > "#{file}"
        attributes #{Contents.root()}/#{index} "#{file}"
        """
      end)
  end

  defp finish(%{"helper" => helper, "token" => token} = record) do
    script =
      script(record, "set -eu\n", fn _index, folder ->
        ~s(rm -rf "#{folder}/#{token}.previous"\n)
      end)

    with {:ok, _} <- HelperContainer.run(helper, script), do: :ok
  end

  defp script(%{"pairs" => pairs}, preamble, fun) do
    preamble <>
      for %{"kind" => "dir", "index" => index} = pair <- pairs, into: "" do
        fun.(index, live(pair, index))
      end
  end

  defp for_files(%{"pairs" => pairs}, fun) do
    for %{"kind" => "file", "index" => index} = pair <- pairs, into: "" do
      fun.(index, live(pair, index))
    end
  end

  @doc "Reads and checks the whole archive, then gives a function that reads it again."
  def reader(manifest, target, config) do
    with :ok <- Archive.verify(manifest, target, config),
         do: {:ok, fn -> Archive.read(manifest, target, config) end}
  end
end
