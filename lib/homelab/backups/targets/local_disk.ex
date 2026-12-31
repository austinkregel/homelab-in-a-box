defmodule Homelab.Backups.Targets.LocalDisk do
  @moduledoc """
  Archives on a filesystem the operator chose.

  The root is required. It raises when unset, the way
  `Homelab.Deployments.PermanentHome.managed_root/0` does, rather than falling back to
  `System.tmp_dir!()` — which is what the release gate does today, putting the
  pre-cutover safety copy in the container's own `/tmp` where a restart erases it.

  A local target protects against losing a volume, not against losing the machine. It
  is the fast path and the one that always works; an off-box target is what survives
  the host.

  Somebody else can be able to write to the folder, a share for example. So nothing in it is
  written over but only made or deleted, and what a path leads through is checked just before
  it is listed, read, written or deleted. A link in it, below the configured folder, is
  refused. The configured folder itself can be a link. What is neither a file nor a folder is
  not opened, because opening a pipe waits for whoever writes to it.

  The check and the use are two steps. Somebody who puts a link in place of a folder between
  them, during a write for example, can still have HIAB make its file where the link leads, or
  delete what has the archive's name there. A file that is there already is not written over.
  """

  @behaviour Homelab.Backups.Target

  alias Homelab.Backups.{Archive, Contents, ReadError}

  @frames_dir "frames"

  # An archive is written beside its place, under its name and this, and renamed when it is
  # whole.
  @partial ".partial"

  @mark "HOMELAB-BACKUPS.txt"
  @mark_text """
  HIAB writes its backups to this folder, and looks for this file before it does. Without
  it, HIAB takes the disk for not mounted and writes nothing here. Keep it with the backups
  when you move or copy them.
  """

  @impl true
  def kind, do: "local_disk"

  @impl true
  def display_name, do: "Local disk"

  @impl true
  def open(config, key, _opts \\ []) do
    root = root!(config)
    dir = object_dir(config, key)
    partial = dir <> @partial

    # One that is there is from a run that is gone, or is not HIAB's.
    with :ok <- remove(root, partial),
         :ok <- make_dir(Path.dirname(dir)),
         :ok <- make_new_dir(partial),
         :ok <- make_new_dir(Path.join(partial, @frames_dir)) do
      {:ok, %{root: root, dir: dir, partial: partial, index: 0, bytes: 0}}
    end
  end

  @impl true
  def write(%{root: root, partial: partial, index: index, bytes: bytes} = handle, frame) do
    path = frame_path(partial, index)
    data = IO.iodata_to_binary(frame)

    with :ok <- no_links(root, Path.dirname(path)),
         :ok <- write_new(path, data) do
      {:ok, %{handle | index: index + 1, bytes: bytes + byte_size(data)}}
    else
      {:error, reason} -> {:error, {:write_failed, path, reason}}
    end
  end

  @impl true
  def close(%{root: root, dir: dir, partial: partial, bytes: bytes, index: index}) do
    # An object that is there already is replaced, as in S3.
    with :ok <- no_links(root, Path.join(partial, @frames_dir)),
         :ok <- sync_dir(Path.join(partial, @frames_dir)),
         :ok <- remove(root, dir),
         :ok <- File.rename(partial, dir),
         :ok <- sync_dir(Path.dirname(dir)) do
      {:ok, %{bytes: bytes, frames: index}}
    else
      {:error, reason} -> {:error, {:write_failed, dir, reason}}
    end
  end

  @impl true
  def abort(%{root: root, partial: partial}) do
    _ = remove(root, partial)
    :ok
  end

  @doc """
  Whether `mark/1` was called on this folder. It was not when the folder is only the place
  where its disk is mounted, and the disk is not.
  """
  @spec marked?(map()) :: boolean()
  def marked?(config), do: config |> mark_path() |> type() == :regular

  @doc "Puts the file in the folder that says it is the destination, making the folder."
  @spec mark(map()) :: :ok | {:error, term()}
  def mark(config) do
    with :ok <- make_dir(root!(config)),
         :ok <- write_new(mark_path(config), @mark_text),
         do: sync_dir(root!(config))
  end

  defp mark_path(config), do: Path.join(root!(config), @mark)

  # -- what else can be in the folder --

  # Whether every part of `path` below the root is a folder, as far as they exist.
  defp no_links(root, path) do
    path
    |> Path.split()
    |> Enum.drop(length(Path.split(root)))
    |> Enum.scan(root, &Path.join(&2, &1))
    |> Enum.find_value(:ok, fn part ->
      case type(part) do
        folder when folder in [:directory, {:error, :enoent}] -> nil
        {:error, reason} -> {:error, reason}
        _other -> {:error, :enotdir}
      end
    end)
  end

  # Of what is at `path` itself: a link is a link.
  defp type(path) do
    with {:ok, %File.Stat{type: type}} <- lstat(path), do: type
  end

  # The functions of `File` have one process of the VM do these two, and a disk that does not
  # answer would keep it, and with it every other use of a file. Here the caller waits itself.
  defp lstat(path) do
    with {:ok, info} <- :file.read_link_info(path, [:raw, time: :posix]),
         do: {:ok, File.Stat.from_record(info)}
  end

  defp ls(dir) do
    with {:ok, names} <- :prim_file.list_dir(dir), do: {:ok, Enum.map(names, &to_string/1)}
  end

  # -- what a power cut leaves --
  #
  # The kernel writes a file, and its name in the directory, some time after it says it
  # has. Each is synced here: the file, and every directory that got a new name.

  defp write_new(path, data) do
    with {:ok, file} <- :file.open(path, [:write, :exclusive, :raw, :binary]) do
      written = with :ok <- :file.write(file, data), do: :file.sync(file)
      closed = :file.close(file)
      with :ok <- written, do: closed
    end
  end

  defp make_dir(dir) do
    if File.dir?(dir) do
      :ok
    else
      parent = Path.dirname(dir)

      with :ok <- make_dir(parent),
           made when made in [:ok, {:error, :eexist}] <- File.mkdir(dir),
           do: sync_dir(parent)
    end
  end

  defp make_new_dir(dir) do
    with :ok <- File.mkdir(dir), do: sync_dir(Path.dirname(dir))
  end

  # A filesystem that cannot sync a directory says `:einval`, and there is no other way to
  # ask it. Postgres goes on there too.
  defp sync_dir(dir) do
    with {:ok, file} <- :file.open(dir, [:read, :raw, :directory]) do
      synced = :file.sync(file)
      :ok = :file.close(file)
      if synced == {:error, :einval}, do: :ok, else: synced
    end
  end

  @impl true
  def read_stream(config, key, opts \\ []) do
    dir = object_dir(config, key)
    limit = Keyword.fetch!(opts, :frame_size) + Archive.frame_overhead()

    case frames(config, key) do
      {:ok, entries} ->
        {:ok,
         entries
         |> Enum.map(&frame_index/1)
         |> Enum.reject(&is_nil/1)
         |> Enum.sort()
         |> Stream.map(&read_frame(frame_path(dir, &1), &1, limit))}

      {:error, reason} ->
        {:error, {:not_found, key, reason}}
    end
  end

  defp frames(config, key) do
    dir = Path.join(object_dir(config, key), @frames_dir)
    with :ok <- no_links(root!(config), dir), do: ls(dir)
  end

  # Whoever can write to the folder can put a file there of any size, and one is read whole.
  defp read_frame(path, index, limit) do
    with type when type in [:regular, :directory] <- type(path),
         {:ok, read} <- File.open(path, [:read, :raw, :binary], &:file.read(&1, limit + 1)),
         {:ok, bytes} when byte_size(bytes) <= limit <- read do
      bytes
    else
      :eof -> ""
      {:error, reason} -> raise ReadError, reason: {:read_failed, reason}
      _larger_or_not_a_file -> raise ReadError, reason: {:frame_tampered, index}
    end
  end

  @impl true
  def stat(config, key) do
    case frames(config, key) do
      {:ok, entries} ->
        dir = Path.join(object_dir(config, key), @frames_dir)

        sizes =
          for entry <- entries,
              {:ok, %File.Stat{type: :regular, size: size}} <- [lstat(Path.join(dir, entry))],
              do: size

        {:ok, %{bytes: Enum.sum(sizes), frames: length(sizes)}}

      {:error, reason} ->
        {:error, {:not_found, key, reason}}
    end
  end

  @impl true
  def list(config, prefix) do
    root = root!(config)
    search = if prefix in [nil, ""], do: root, else: Path.join(root, prefix)

    # With the dot it is what a link leads to, which only the root can be.
    if no_links(root, search) == :ok and type(search <> "/.") == :directory do
      {:ok,
       search
       |> archive_dirs()
       |> Enum.map(fn dir ->
         key = dir |> Path.relative_to(root) |> to_string()

         case stat(config, key) do
           {:ok, meta} -> Map.put(meta, :key, key)
           {:error, _} -> nil
         end
       end)
       |> Enum.reject(&is_nil/1)
       |> Enum.sort_by(& &1.key)}
    else
      {:ok, []}
    end
  end

  # An archive is a directory holding a `frames` directory, and keys nest
  # (`<service>/<timestamp>`), so this walks rather than reading one level. Listing only
  # the top level found the service directory and none of the archives inside it.
  defp archive_dirs(dir) do
    cond do
      type(Path.join(dir, @frames_dir)) == :directory ->
        [dir]

      true ->
        case ls(dir) do
          {:ok, entries} ->
            entries
            |> Enum.reject(&String.ends_with?(&1, @partial))
            |> Enum.map(&Path.join(dir, &1))
            |> Enum.filter(&(type(&1) == :directory))
            |> Enum.flat_map(&archive_dirs/1)

          {:error, _} ->
            []
        end
    end
  end

  @impl true
  def delete(config, key), do: remove(root!(config), object_dir(config, key))

  @impl true
  def discard(config, key) do
    dir = object_dir(config, key)
    with :ok <- remove(root!(config), dir <> @partial), do: remove(root!(config), dir)
  end

  # A link at `path`, or anywhere in it, is deleted itself.
  defp remove(root, path) do
    with :ok <- no_links(root, Path.dirname(path)) do
      case File.rm_rf(path) do
        {:ok, _} -> :ok
        {:error, reason, _} -> {:error, reason}
      end
    end
  end

  @doc "The configured root, raising when the operator has not chosen one."
  def root!(config) do
    case Map.get(config, :root) || Map.get(config, "root") do
      root when is_binary(root) and root != "" ->
        if Path.type(root) == :absolute do
          root
        else
          raise ArgumentError, """
          The backup root must be an absolute host path, got #{inspect(root)}.

          A relative root resolves against whatever directory this process happens to
          be running in, which is not a location anybody chose to keep backups.
          """
        end

      _ ->
        raise ArgumentError, """
        No backup root is configured for the local target.

        Every archive written here would otherwise land in a temporary directory that
        the next container restart erases. Set one under Settings -> Backups, and make
        sure it is bind-mounted into this container.
        """
    end
  end

  @doc """
  Whether files at `path` outlive the container this code runs in, by its mount table
  (`/proc/self/mountinfo`).

  A folder nothing is mounted at is part of the container, and is deleted with it. So is
  what is kept in memory.
  """
  @spec kept?(String.t(), String.t()) :: boolean()
  def kept?(path, mountinfo \\ File.read!("/proc/self/mountinfo")) do
    path = Path.expand(path)

    # The deepest mount holds the path, and of two at one place the later one.
    {point, filesystem} =
      mountinfo
      |> String.split("\n", trim: true)
      |> Enum.map(&mount_point/1)
      |> Enum.filter(fn {point, _filesystem} -> Contents.within?(path, point) end)
      |> Enum.reverse()
      |> Enum.max_by(fn {point, _filesystem} -> length(Path.split(point)) end)

    point != "/" and filesystem not in ["tmpfs", "ramfs"]
  end

  # `36 35 98:0 /source /point rw,noatime master:1 - ext3 /dev/root rw`, with any number of
  # fields before the dash.
  defp mount_point(line) do
    [mount, filesystem] = String.split(line, " - ", parts: 2)
    point = mount |> String.split(" ") |> Enum.at(4)

    {unescape(point), filesystem |> String.split(" ") |> hd()}
  end

  # The kernel writes a space, a tab, a newline and a backslash as `\040` and so on.
  defp unescape(point) do
    Regex.replace(~r/\\([0-7]{3})/, point, fn _, octal -> <<String.to_integer(octal, 8)>> end)
  end

  defp object_dir(config, key), do: Path.join(root!(config), key)

  defp frame_path(dir, index),
    do: Path.join([dir, @frames_dir, index |> Integer.to_string() |> String.pad_leading(8, "0")])

  defp frame_index(name) do
    case Integer.parse(name) do
      {index, ""} -> index
      _ -> nil
    end
  end
end
