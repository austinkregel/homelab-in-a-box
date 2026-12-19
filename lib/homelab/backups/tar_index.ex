defmodule Homelab.Backups.TarIndex do
  @moduledoc """
  Reads a tar as it goes past, counting its entries and checking that it ends.

  The daemon answers an archive request with 200 before it has read a single file. A file
  it then cannot read is left out of the tar, and a failure part way through ends the tar
  early; neither changes the answer. So the stream itself has to say whether it is whole:
  `finish/1` refuses one that does not end with a tar's end marker, and `entries/1` says
  what was in it, to hold against what is on the disk.

  Entries are counted under the second part of their path, which in a backup's archive is
  the mount they came from (`hiab/<index>/…`).

  Only headers are read. File contents are skipped without being copied, so this holds at
  most one header, or one extended header, at a time.
  """

  @block 512
  @zero_block :binary.copy(<<0>>, @block)

  # An extended header holds a path and a few attributes of one entry.
  @max_extended 1024 * 1024

  defstruct state: :header, buffer: <<>>, entries: %{}, pax_size: nil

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

  defp needed({:extended, _size, padded}), do: padded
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

  defp take({:extended, size, _padded}, data, index) do
    <<records::binary-size(size), _padding::binary>> = data

    with {:ok, pax_size} <- pax_size(records),
         do: {:ok, %{index | state: :header, pax_size: pax_size}}
  end

  # An extended header describes the entry after it, and only its size matters here. The
  # others carry a global default, or the long name of the next entry.
  defp entry("x", size, _block, _index) when size > @max_extended,
    do: {:error, :tar_malformed}

  defp entry("x", size, _block, index),
    do: {:ok, %{index | state: {:extended, size, padded(size)}}}

  defp entry(type, size, _block, index) when type in ["g", "L", "K"],
    do: {:ok, %{index | state: {:skip, padded(size)}}}

  defp entry(_type, size, block, index) do
    size = index.pax_size || size

    {:ok,
     %{
       index
       | state: {:skip, padded(size)},
         pax_size: nil,
         entries: Map.update(index.entries, group(block), 1, &(&1 + 1))
     }}
  end

  defp padded(size), do: div(size + @block - 1, @block) * @block

  defp type(block), do: binary_part(block, 156, 1)

  defp group(block) do
    name = block |> binary_part(0, 100) |> text()

    case String.split(name, "/", parts: 3) do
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
  defp pax_size(records, size \\ nil)
  defp pax_size(<<>>, size), do: {:ok, size}

  defp pax_size(records, size) do
    with {length, " " <> _} <- Integer.parse(records),
         true <- length > 0 and length <= byte_size(records),
         <<record::binary-size(length), rest::binary>> = records,
         [_length, pair] <- :binary.split(record, " "),
         {:ok, size} <- record_size(pair, size) do
      pax_size(rest, size)
    else
      _ -> {:error, :tar_malformed}
    end
  end

  defp record_size("size=" <> value, _size) do
    case Integer.parse(value) do
      {size, "\n"} -> {:ok, size}
      _ -> :error
    end
  end

  defp record_size(_pair, size), do: {:ok, size}
end
