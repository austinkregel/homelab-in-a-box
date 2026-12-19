defmodule Homelab.Backups.Contents do
  @moduledoc """
  What a backup of an app holds: the files in its volumes and host folders.

  HIAB's own container mounts none of them, so everything here is read through the Docker
  daemon, by a helper container that mounts what the app mounts.

  ## Which mounts

  `plan/2` asks the orchestrator what the app really mounts, and a helper what is behind
  each mount. The helper's own mount table answers that as the kernel sees it: through a
  symlink, for a volume whose driver mounts a share, and for a filesystem mounted
  somewhere inside a folder. A mount is then one of:

    * **on disk**, and backed up;
    * **a network share**, and skipped: a NAS is not this host's to back up;
    * **in memory, or not files at all** (`tmpfs`, `/proc`, a socket, a device), and
      skipped, because it has nothing that outlives a reboot;
    * **borrowed** from another app (`Homelab.Deployments.VolumeSpec`), and skipped: it is
      in that app's backup;
    * **anything else**, which fails the backup. A filesystem HIAB does not know could be
      a share or a disk, and either guess can cost the operator their data.

  A filesystem mounted inside a folder is a mount of its own here, so a share inside a
  folder that is on disk is left out and the folder is not.

  What is skipped is in the plan with its reason, and stays with the archive's manifest.

  ## The archive

  One tar for the whole app, with each mount under `hiab/<index>`. Mounting them side by
  side rather than nested as the app has them means a folder mounted inside another is in
  the tar once, and so is whatever it hides.
  """

  import Ecto.Query

  alias Homelab.Backups.{Mount, TarIndex}
  alias Homelab.Deployments.{Access, Deployment, SpecBuilder, VolumeSpec}
  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.Repo

  @root "/hiab"

  @network_filesystems ~w(cifs smb3 nfs nfs4)

  # Filesystems of the kernel's own, and those that live in memory. A folder on one is
  # gone after a reboot.
  @memory_filesystems ~w(tmpfs ramfs devtmpfs devpts proc sysfs cgroup cgroup2 securityfs
                         debugfs tracefs configfs bpf mqueue hugetlbfs pstore efivarfs
                         fusectl binfmt_misc)

  # On disk without the kernel saying so: it lists ZFS and overlay among the filesystems
  # that need no block device of their own.
  @disk_filesystems ~w(zfs overlay)

  @typedoc """
  One mount a backup holds. `inside` are the mount points within it, relative to it: what
  is mounted there is not part of it.
  """
  @type part :: %{
          index: non_neg_integer(),
          path: String.t(),
          kind: :dir | :file,
          type: String.t(),
          source: String.t(),
          filesystem: String.t(),
          inside: [String.t()]
        }

  @type skipped :: %{path: String.t(), source: String.t() | nil, reason: atom(), detail: term()}

  @type plan :: %{parts: [part()], skipped: [skipped()]}

  @doc """
  Works out what a backup of `deployment` holds. Nothing of the app's is stopped or
  written to.

  `track` is called with the id of each helper before it is started, so that one left
  behind by a crash can be found.
  """
  @spec plan(Deployment.t(), (String.t() -> :ok)) :: {:ok, plan()} | {:error, term()}
  def plan(%Deployment{} = deployment, track) do
    deployment = Repo.preload(deployment, [:tenant, :app_template])

    with {:ok, mounts} <- mounts(deployment),
         {candidates, skipped} = split_unreadable(mounts, borrowed_paths(deployment)),
         :ok <- check_types(candidates),
         :ok <- check_volumes_exist(candidates),
         :ok <- check_breadth(candidates),
         {:ok, found} <- probe(candidates, track),
         {:ok, parts, more_skipped} <- classify(found, mounts),
         :ok <- check_shares_still_mounted(deployment, parts),
         skipped = skipped ++ more_skipped,
         :ok <- check_any(parts, skipped) do
      remember(deployment, parts, more_skipped)

      {:ok,
       %{
         parts:
           parts |> Enum.with_index() |> Enum.map(fn {part, i} -> Map.put(part, :index, i) end),
         skipped: skipped
       }}
    end
  end

  # -- what the app mounts --

  defp mounts(%Deployment{external_id: nil} = deployment), do: configured_mounts(deployment)

  defp mounts(%Deployment{external_id: id} = deployment) do
    case Homelab.Config.orchestrator().mounts(id) do
      {:ok, mounts} -> {:ok, mounts}
      {:error, :not_found} -> configured_mounts(deployment)
      {:error, reason} -> {:error, {:mounts_unreadable, reason}}
    end
  end

  # An app with no container has what its settings say.
  defp configured_mounts(deployment), do: {:ok, SpecBuilder.volumes(deployment)}

  # The daemon creates a volume that does not exist when something mounts it, and an empty
  # one would be backed up as if it were the app's data.
  defp check_volumes_exist(mounts) do
    mounts
    |> Enum.filter(&(&1.type == "volume"))
    |> Enum.reduce_while(:ok, fn %{source: name}, ok ->
      case Client.get("/volumes/#{URI.encode(name, &URI.char_unreserved?/1)}") do
        {:ok, _volume} -> {:cont, ok}
        {:error, {:not_found, _}} -> {:halt, {:error, {:volume_missing, name}}}
        {:error, reason} -> {:halt, {:error, {:mounts_unreadable, reason}}}
      end
    end)
  end

  defp borrowed_paths(deployment) do
    deployment
    |> Access.effective_volumes()
    |> Enum.map(&VolumeSpec.normalize/1)
    |> Enum.filter(& &1["borrowed"])
    |> MapSet.new(& &1["container_path"])
  end

  defp split_unreadable(mounts, borrowed) do
    {skipped, candidates} =
      Enum.split_with(mounts, &(&1.type == "tmpfs" or MapSet.member?(borrowed, &1.target)))

    {candidates,
     Enum.map(skipped, fn mount ->
       reason = if mount.type == "tmpfs", do: :memory, else: :borrowed
       %{path: mount.target, source: mount.source, reason: reason, detail: nil}
     end)}
  end

  # A Swarm service can mount a volume it does not name, and each of its tasks then gets
  # one of its own.
  defp check_types(mounts) do
    Enum.find_value(mounts, :ok, fn
      %{source: nil, target: target} -> {:error, {:unsupported_mount, target, "unnamed volume"}}
      %{type: type} when type in ["bind", "volume"] -> nil
      %{type: type, target: target} -> {:error, {:unsupported_mount, target, type}}
    end)
  end

  # A folder that holds Docker's own directory holds every app's volumes and every image
  # on the host, `/` among them. No app's data is that folder.
  defp check_breadth(mounts) do
    binds = Enum.filter(mounts, &(&1.type == "bind"))

    with [_ | _] <- binds, {:ok, docker_root} <- docker_root() do
      case Enum.find(binds, &within?(docker_root, &1.source)) do
        nil -> :ok
        %{target: target, source: source} -> {:error, {:mount_holds_docker, target, source}}
      end
    else
      [] -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp docker_root do
    case Client.get("/info") do
      {:ok, %{"DockerRootDir" => root}} when is_binary(root) and root != "" -> {:ok, root}
      {:ok, other} -> {:error, {:mounts_unreadable, {:unexpected_info_body, other}}}
      {:error, reason} -> {:error, {:mounts_unreadable, reason}}
    end
  end

  # -- what is behind each mount --

  defp probe([], _track), do: {:ok, []}

  defp probe(mounts, track) do
    indexed = Enum.with_index(mounts)

    binds =
      for {mount, index} <- indexed, do: helper_mount(mount, "#{@root}/#{index}", read_only: true)

    with {:ok, id} <- HelperContainer.create(binds, "backup"),
         :ok <- track.(id) do
      result = HelperContainer.run(id, probe_script())

      with :ok <- HelperContainer.remove(id), {:ok, output} <- result do
        read_probe(output, indexed)
      end
    end
  end

  # The mount table escapes a space in a path as `\\040`, which printf turns back.
  defp probe_script do
    """
    set -eu
    cat /proc/filesystems
    echo ==mounts
    grep ' #{@root}/' /proc/self/mountinfo
    echo ==kinds
    awk '$5 ~ "^#{@root}/" { print $5 }' /proc/self/mountinfo | while read -r point; do
      path=$(printf "$(printf '%s' "$point" | sed 's/%/%%/g')")
      if [ -d "$path" ]; then kind=dir
      elif [ -f "$path" ]; then kind=file
      else kind=other; fi
      echo "$kind $point"
    done
    """
  end

  defp read_probe(output, indexed) do
    with [filesystems, rest] <- String.split(output, "==mounts\n", parts: 2),
         [table, kinds] <- String.split(rest, "==kinds\n", parts: 2) do
      on_disk = disk_filesystems(filesystems)

      kinds =
        for line <- String.split(kinds, "\n", trim: true), into: %{} do
          [kind, point] = String.split(line, " ", parts: 2)
          {unescape(point), kind}
        end

      table =
        for line <- String.split(table, "\n", trim: true) do
          entry = parse_mount_line(line)

          Map.merge(entry, %{
            kind: kinds[entry.point],
            storage: storage(entry.filesystem, on_disk)
          })
        end

      {:ok, Enum.map(indexed, fn {mount, index} -> found(mount, "#{@root}/#{index}", table) end)}
    else
      _ -> {:error, {:mounts_unreadable, {:unexpected_output, output}}}
    end
  end

  # The kernel marks a filesystem that needs no disk of its own `nodev`.
  defp disk_filesystems(listing) do
    for line <- String.split(listing, "\n", trim: true),
        not String.starts_with?(line, "nodev"),
        into: MapSet.new(@disk_filesystems),
        do: String.trim(line)
  end

  # `36 35 98:0 /root /mount/point rw,noatime master:1 - ext4 /dev/sda1 rw`, with any
  # number of optional fields before the dash.
  defp parse_mount_line(line) do
    [left, right] = String.split(line, " - ", parts: 2)
    point = left |> String.split(" ") |> Enum.at(4) |> unescape()
    [filesystem, device | _options] = String.split(right, " ")
    %{point: point, filesystem: filesystem, device: unescape(device)}
  end

  defp unescape(text) do
    Regex.replace(~r/\\([0-7]{3})/, text, fn _, octal -> <<String.to_integer(octal, 8)>> end)
  end

  defp storage(filesystem, on_disk) do
    cond do
      filesystem in @network_filesystems -> :network
      filesystem in @memory_filesystems -> :memory
      MapSet.member?(on_disk, filesystem) -> :disk
      true -> :unknown
    end
  end

  # A later line at the same point is mounted over the earlier one.
  defp found(mount, point, table) do
    here = table |> Enum.filter(&(&1.point == point)) |> List.last()

    inside =
      table
      |> Enum.filter(&String.starts_with?(&1.point, point <> "/"))
      |> Enum.reverse()
      |> Enum.uniq_by(& &1.point)
      |> Enum.reverse()
      |> Enum.map(&Map.put(&1, :relative, String.replace_prefix(&1.point, point <> "/", "")))

    %{mount: mount, here: here, inside: inside}
  end

  # -- deciding --

  defp classify(found, mounts) do
    targets = Enum.map(mounts, & &1.target)

    with :ok <- check_volumes_hold_no_mounts(found), :ok <- check_inside_are_folders(found) do
      found |> Enum.flat_map(&expand(&1, targets)) |> sort_out()
    end
  end

  # The daemon can be asked for a folder without what is mounted inside it, but not for a
  # volume, so a filesystem mounted inside a volume could not be left out.
  defp check_volumes_hold_no_mounts(found) do
    case Enum.find(found, &(&1.mount.type == "volume" and &1.inside != [])) do
      nil ->
        :ok

      %{mount: mount, inside: [first | _]} ->
        {:error, {:mount_inside_volume, mount.source, first.relative}}
    end
  end

  # A file that something is mounted on cannot be covered (`mounts_alone/3`) or replaced, so
  # a backup of the folder around it could not be put back.
  defp check_inside_are_folders(found) do
    Enum.find_value(found, :ok, fn %{mount: mount, inside: inside} ->
      with %{relative: relative} <- Enum.find(inside, &(&1.kind != "dir")),
           do: {:error, {:file_mounted_inside, mount.target, Path.join(mount.source, relative)}}
    end)
  end

  defp sort_out(entries) do
    entries
    |> Enum.reduce_while({:ok, [], []}, fn entry, {:ok, parts, skipped} ->
      case decide(entry) do
        {:part, part} -> {:cont, {:ok, [part | parts], skipped}}
        {:skip, skip} -> {:cont, {:ok, parts, [skip | skipped]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, parts, skipped} -> {:ok, Enum.reverse(parts), Enum.reverse(skipped)}
      error -> error
    end
  end

  # A mount, and each filesystem mounted inside it that the app can see. One under
  # another of the app's own mounts is hidden from the app by it.
  defp expand(%{mount: mount, here: here, inside: inside}, targets) do
    visible =
      Enum.reject(inside, fn %{relative: relative} ->
        path = Path.join(mount.target, relative)

        Enum.any?(
          targets,
          &(&1 != mount.target and within?(&1, mount.target) and within?(path, &1))
        )
      end)

    own = %{
      path: mount.target,
      type: mount.type,
      source: mount.source,
      seen: here,
      inside: Enum.map(inside, & &1.relative)
    }

    nested =
      for %{relative: relative} = seen <- visible do
        %{
          path: Path.join(mount.target, relative),
          type: "bind",
          source: Path.join(mount.source, relative),
          seen: seen,
          inside:
            for(
              %{relative: other} <- inside,
              String.starts_with?(other, relative <> "/"),
              do: String.replace_prefix(other, relative <> "/", "")
            )
        }
      end

    [own | nested]
  end

  defp decide(%{seen: nil, path: path}), do: {:error, {:mounts_unreadable, {:not_mounted, path}}}

  defp decide(%{seen: seen, path: path, source: source} = entry) do
    case {seen.storage, seen.kind} do
      {:network, _} ->
        {:skip, skip(entry, :network)}

      {:memory, _} ->
        {:skip, skip(entry, :memory)}

      {_, "other"} ->
        {:skip, skip(entry, :not_files)}

      {:disk, kind} when kind in ["dir", "file"] ->
        {:part,
         %{
           path: path,
           kind: if(kind == "dir", do: :dir, else: :file),
           type: entry.type,
           source: source,
           filesystem: seen.filesystem,
           inside: entry.inside
         }}

      {:unknown, _} ->
        {:error, {:unknown_filesystem, path, source, seen.filesystem}}
    end
  end

  defp skip(%{path: path, source: source, seen: seen}, reason),
    do: %{path: path, source: source, reason: reason, detail: seen}

  defp check_any([], []), do: {:error, :no_mounts}
  defp check_any([], skipped), do: {:error, {:nothing_to_back_up, Enum.map(skipped, & &1.path)}}
  defp check_any(_parts, _skipped), do: :ok

  # -- what it was last time --

  # The same folder, on a share when HIAB last looked and on the host's own disk now: the
  # share is not mounted, and what is there instead is the empty folder it mounts on.
  defp check_shares_still_mounted(%Deployment{id: id}, parts) do
    shares =
      Mount
      |> where([m], m.deployment_id == ^id and m.storage == :network)
      |> select([m], {m.container_path, m.source})
      |> Repo.all()
      |> MapSet.new()

    case Enum.find(parts, &MapSet.member?(shares, {&1.path, &1.source})) do
      nil -> :ok
      part -> {:error, {:share_not_mounted, part.path, part.source}}
    end
  end

  defp remember(%Deployment{id: id}, parts, skipped) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    rows =
      for part <- parts do
        %{path: part.path, source: part.source, storage: :disk, filesystem: part.filesystem}
      end ++
        for %{detail: %{storage: storage} = seen} = skip <- skipped, storage != :disk do
          %{path: skip.path, source: skip.source, storage: storage, filesystem: seen.filesystem}
        end

    rows =
      Enum.map(rows, fn row ->
        %{
          deployment_id: id,
          container_path: row.path,
          source: row.source,
          storage: row.storage,
          filesystem: row.filesystem,
          inserted_at: now,
          updated_at: now
        }
      end)

    Repo.insert_all(Mount, rows,
      on_conflict: {:replace, [:source, :storage, :filesystem, :updated_at]},
      conflict_target: [:deployment_id, :container_path]
    )

    :ok
  end

  # -- reading --

  @doc """
  The bytes of a backup of `plan`, as a source for `Homelab.Backups.Archive.create/5`, and
  how many entries each part has, by index.

  The app must be paused. The source fails with `{:files_missed, path, expected, read}`
  when the tar the daemon sent does not have every file the mount has: the daemon leaves
  out a file it could not read, and files come and go while something else is still
  writing to the folder.
  """
  @spec open(plan(), (String.t() -> :ok)) ::
          {:ok, %{source: Homelab.Backups.Archive.source(), helper: String.t(), entries: map()}}
          | {:error, term()}
  def open(%{parts: parts}, track) do
    mounts = Enum.flat_map(parts, &mounts_alone(&1, "#{@root}/#{&1.index}", read_only: true))

    with {:ok, id} <- HelperContainer.create(mounts, "backup"),
         :ok <- track.(id),
         {:ok, output} <- HelperContainer.run(id, count_script(parts)),
         {:ok, entries} <- read_counts(output, parts) do
      {:ok, %{source: source(id, parts, entries), helper: id, entries: entries}}
    end
  end

  # A socket cannot be in a tar, and means nothing without the process that made it.
  defp count_script(parts) do
    "set -euo pipefail\n" <>
      Enum.map_join(parts, "\n", fn %{index: index} ->
        ~s(echo "#{index} $(find #{@root}/#{index} ! -type s -print0 | tr -dc '\\000' | wc -c\)")
      end) <> "\n"
  end

  defp read_counts(output, parts) do
    counts =
      for line <- String.split(output, "\n", trim: true),
          [index, count] <- [String.split(line, " ", trim: true)],
          into: %{},
          do: {String.to_integer(index), String.to_integer(count)}

    if Enum.all?(parts, &is_map_key(counts, &1.index)),
      do: {:ok, counts},
      else: {:error, {:mounts_unreadable, {:unexpected_output, output}}}
  end

  defp source(helper, parts, entries) do
    fn acc, fun ->
      path = "/containers/#{helper}/archive?path=#{@root}"

      with {:ok, {tar, acc}} <-
             Client.get_stream(path, {TarIndex.new(), acc}, &indexed(&1, &2, fun)),
           {:ok, tar} <- TarIndex.finish(tar),
           :ok <- check_entries(parts, entries, TarIndex.entries(tar)) do
        {:ok, acc}
      end
    end
  end

  defp indexed(chunk, {tar, acc}, fun) do
    with {:ok, tar} <- TarIndex.feed(tar, chunk), {:cont, acc} <- fun.(chunk, acc) do
      {:cont, {tar, acc}}
    else
      {:error, reason} -> {:halt, reason}
      {:halt, reason} -> {:halt, reason}
    end
  end

  defp check_entries(parts, expected, read) do
    Enum.find_value(parts, :ok, fn %{index: index, path: path} ->
      expected = Map.fetch!(expected, index)
      read = Map.get(read, to_string(index), 0)
      if read != expected, do: {:error, {:files_missed, path, expected, read}}
    end)
  end

  @doc """
  The mounts that give a helper container one part, in the Engine API's form, without what
  is mounted inside it.

  A folder mounted without its inner mounts (`NonRecursive`) is that only for what runs in
  the helper. The daemon's archive endpoints mount them anyway, and would read a whole
  share, or write to it. So each has an empty volume of the helper's own over it, which
  goes with the helper (`HelperContainer.remove/1`).
  """
  def mounts_alone(%{inside: inside} = part, target, opts \\ []) do
    covers =
      for relative <- inside,
          not Enum.any?(inside, &(&1 != relative and within?(relative, &1))) do
        %{
          "Type" => "volume",
          "Target" => Path.join(target, relative),
          "VolumeOptions" => %{"NoCopy" => true}
        }
      end

    [helper_mount(part, target, Keyword.put(opts, :alone, true)) | covers]
  end

  defp helper_mount(%{type: type, source: source}, target, opts) do
    mount = %{
      "Type" => type,
      "Source" => source,
      "Target" => target,
      "ReadOnly" => Keyword.get(opts, :read_only, false)
    }

    case type do
      "volume" ->
        Map.put(mount, "VolumeOptions", %{"NoCopy" => true})

      "bind" ->
        Map.put(mount, "BindOptions", %{"NonRecursive" => Keyword.get(opts, :alone, false)})
    end
  end

  @doc "Whether `path` is `folder` or somewhere inside it."
  def within?(path, folder) do
    path = Path.split(path)
    folder = Path.split(folder)
    Enum.take(path, length(folder)) == folder
  end

  # -- the manifest --

  @doc "The plan as an archive's manifest keeps it, in JSON's own types."
  def to_manifest(%{parts: parts, skipped: skipped}, entries) do
    %{
      "mounts" =>
        for part <- parts do
          %{
            "index" => part.index,
            "path" => part.path,
            "kind" => to_string(part.kind),
            "type" => part.type,
            "source" => part.source,
            "filesystem" => part.filesystem,
            "entries" => Map.fetch!(entries, part.index)
          }
        end,
      "skipped" =>
        for skip <- skipped do
          %{
            "path" => skip.path,
            "source" => skip.source,
            "reason" => to_string(skip.reason),
            "filesystem" => skip.detail && skip.detail.filesystem
          }
        end
    }
  end

  @doc "The folder every mount of a helper sits under."
  def root, do: @root
end
