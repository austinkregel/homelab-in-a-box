defmodule Homelab.Backups.TarIndex do
  @moduledoc """
  Reads a tar as it goes past, counting its entries and checking that it ends.

  The daemon answers an archive request with 200 before it has read a single file. A file
  it then cannot read is left out of the tar, and a failure part way through ends the tar
  early; neither changes the answer. So the stream itself has to say whether it is whole:
  `finish/1` refuses one that does not end with a tar's end marker, and `entries/1` says
  what was in it, to hold against what is on the disk.

  Entries are counted under the second part of their path, which in a backup's archive is
  the mount they came from (`hiab/<index>/…`). A path too long for the header's 100-byte
  name field is somewhere else, and the name field alone would put the entry under the
  wrong mount: in a PAX extended header's `path`, in a GNU long-name entry before the
  header, or split at a slash between the USTAR prefix field and the name field. The
  daemon (Go's `archive/tar`, given moby's headers) splits every path it can, which is
  most of those from 101 to 255 bytes, and writes a PAX `path` for the rest. GNU long
  names come from GNU tar.

  Only headers are read. File contents are skipped without being copied, so this holds at
  most one header, or one extended header, at a time.
  """

  @block 512
  @zero_block :binary.copy(<<0>>, @block)

  # An extended header, or a GNU long name, holds a path and a few attributes of one entry.
  @max_extended 1024 * 1024

  defstruct state: :header, buffer: <<>>, entries: %{}, pax_size: nil, path: nil

  @type t :: %__MODULE__{}

  def new, do: %__MODULE__{}

  @doc "Reads the next bytes of the tar."
  @spec feed(t(), binary()) :: {:ok, t()} | {:error, term()}
  def feed(%__MODULE__{state: :ended} = index, _bytes), do: {:ok, index}
  def feed(%__MODULE__{} = index, <<>>), do: {:ok, index}

  def feed(%__MODULE__{state: {:skip, left}} = index, bytes) when byte_size(bytes) < left,
    do: {:ok, %{index | state: {:skip, left - byte_size(bytes)}}}

  def feed(%__MODULE__{state: {:skip, left}} = index, bytes) do
    <<_contents::binary-size(left), rest::binary>> = bytes
    feed(%{index | state: :header}, rest)
  end

  def feed(%__MODULE__{state: state, buffer: buffer} = index, bytes) do
    needed = needed(state)

    case buffer <> bytes do
      <<chunk::binary-size(needed), rest::binary>> ->
        with {:ok, index} <- take(state, chunk, %{index | buffer: <<>>}), do: feed(index, rest)

      partial ->
        {:ok, %{index | buffer: partial}}
    end
  end

  defp needed({:extended, _kind, _size, padded}), do: padded
  defp needed(_header_or_end), do: @block

  @doc "Confirms the tar ended where a tar ends."
  @spec finish(t()) :: {:ok, t()} | {:error, :tar_incomplete}
  def finish(%__MODULE__{state: :ended} = index), do: {:ok, index}
  def finish(%__MODULE__{}), do: {:error, :tar_incomplete}

  @doc "How many entries there were under each second path part, and `nil` for the rest."
  def entries(%__MODULE__{entries: entries}), do: entries

  defp take(:header, @zero_block, index), do: {:ok, %{index | state: :end}}
  defp take(:end, @zero_block, index), do: {:ok, %{index | state: :ended}}
  defp take(:end, _block, _index), do: {:error, :tar_malformed}

  defp take(:header, block, index) do
    with :ok <- check_sum(block), {:ok, size} <- size(block) do
      entry(type(block), size, block, index)
    end
  end

  defp take({:extended, :pax, size, _padded}, data, index) do
    <<records::binary-size(size), _padding::binary>> = data

    with {:ok, pax} <- pax(records, %{size: nil, path: nil}) do
      {:ok, %{index | state: :header, pax_size: pax.size, path: pax.path || index.path}}
    end
  end

  # A GNU long name is the next entry's path, ended by a NUL or by its size.
  defp take({:extended, :long_name, size, _padded}, data, index) do
    <<name::binary-size(size), _padding::binary>> = data
    {:ok, %{index | state: :header, path: text(name)}}
  end

  # An extended header, or a GNU long name, describes the entry after it: its size and its
  # path matter here. A global header carries a default for every entry, and a long link
  # name is where a link points, so neither says where an entry is.
  defp entry(type, size, _block, _index) when type in ["x", "L"] and size > @max_extended,
    do: {:error, :tar_malformed}

  defp entry("x", size, _block, index),
    do: {:ok, %{index | state: {:extended, :pax, size, padded(size)}}}

  defp entry("L", size, _block, index),
    do: {:ok, %{index | state: {:extended, :long_name, size, padded(size)}}}

  defp entry(type, size, _block, index) when type in ["g", "K"],
    do: {:ok, %{index | state: {:skip, padded(size)}}}

  defp entry(_type, size, block, index) do
    size = index.pax_size || size
    group = group(index.path || name(block))

    {:ok,
     %{
       index
       | state: {:skip, padded(size)},
         pax_size: nil,
         path: nil,
         entries: Map.update(index.entries, group, 1, &(&1 + 1))
     }}
  end

  defp padded(size), do: div(size + @block - 1, @block) * @block

  defp type(block), do: binary_part(block, 156, 1)

  # A USTAR header (magic "ustar\0") can split a long path at a slash, putting what comes
  # before it in the prefix field. A GNU header ("ustar  \0") keeps other fields there.
  defp name(block) do
    name = block |> binary_part(0, 100) |> text()

    with "ustar\0" <- binary_part(block, 257, 6),
         prefix when prefix != "" <- block |> binary_part(345, 155) |> text() do
      prefix <> "/" <> name
    else
      _ -> name
    end
  end

  defp group(path) do
    case String.split(path, "/", parts: 3) do
      [_root, group | _rest] when group != "" -> group
      _ -> nil
    end
  end

  # A size too large for its octal field is written in base 256, marked by the top bit.
  defp size(block) do
    case binary_part(block, 124, 12) do
      <<1::1, size::95>> -> {:ok, size}
      field -> octal(field)
    end
  end

  defp check_sum(block) do
    <<before::binary-size(148), field::binary-size(8), rest::binary>> = block
    sum = sum(before) + 8 * ?\s + sum(rest)

    case octal(field) do
      {:ok, ^sum} -> :ok
      _ -> {:error, :tar_malformed}
    end
  end

  defp sum(bytes), do: for(<<byte <- bytes>>, reduce: 0, do: (total -> total + byte))

  defp octal(field) do
    case field |> text() |> String.trim() |> Integer.parse(8) do
      {value, ""} when value >= 0 -> {:ok, value}
      _ -> {:error, :tar_malformed}
    end
  end

  defp text(field), do: field |> :binary.split(<<0>>) |> hd()

  # Records are `<length> <key>=<value>\n`, where the length counts the whole record.
  defp pax(<<>>, pax), do: {:ok, pax}

  defp pax(records, pax) do
    with {length, " " <> _} <- Integer.parse(records),
         true <- length > 0 and length <= byte_size(records),
         <<record::binary-size(length), rest::binary>> = records,
         [_length, pair] <- :binary.split(record, " "),
         {:ok, pax} <- record(pair, pax) do
      pax(rest, pax)
    else
      _ -> {:error, :tar_malformed}
    end
  end

  defp record("size=" <> value, pax) do
    case Integer.parse(value) do
      {size, "\n"} -> {:ok, %{pax | size: size}}
      _ -> :error
    end
  end

  # A name can hold a newline, so only the record's own last one ends the path.
  defp record("path=" <> value, pax) do
    if String.ends_with?(value, "\n"),
      do: {:ok, %{pax | path: binary_part(value, 0, byte_size(value) - 1)}},
      else: :error
  end

  defp record(_pair, pax), do: {:ok, pax}
end
