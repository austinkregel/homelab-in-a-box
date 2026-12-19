defmodule Homelab.Backups.TarIndexTest do
  @moduledoc """
  The daemon answers 200 before it reads a file, so the tar itself has to say whether it is
  whole. These read tars written by the system's `tar`.
  """
  use ExUnit.Case, async: true

  alias Homelab.Backups.TarIndex

  setup do
    dir = Path.join(System.tmp_dir!(), "tar-index-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  defp tar(dir, files, format \\ "pax") do
    for {name, contents} <- files do
      path = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end

    {tar, 0} = System.cmd("tar", ["--format=#{format}", "-cf", "-", "-C", dir, "hiab"])
    tar
  end

  defp read(tar, size) do
    tar
    |> pieces(size)
    |> Enum.reduce_while({:ok, TarIndex.new()}, fn piece, {:ok, index} ->
      case TarIndex.feed(index, piece) do
        {:ok, index} -> {:cont, {:ok, index}}
        error -> {:halt, error}
      end
    end)
  end

  defp pieces(<<>>, _size), do: []

  defp pieces(bytes, size) do
    size = min(size, byte_size(bytes))
    <<piece::binary-size(size), rest::binary>> = bytes
    [piece | pieces(rest, size)]
  end

  @files [
    {"hiab/0/a", ""},
    {"hiab/0/sub/b", "some text"},
    {"hiab/1/c", :binary.copy("x", 3000)},
    {"hiab/10/exactly a block", :binary.copy("y", 512)}
  ]

  for size <- [1, 7, 512, 513, 100_000] do
    test "counts what is under each mount, read #{size} bytes at a time", %{dir: dir} do
      assert {:ok, index} = dir |> tar(@files) |> read(unquote(size))
      assert {:ok, index} = TarIndex.finish(index)
      # Each mount's own directory is an entry too.
      assert TarIndex.entries(index) == %{nil => 1, "0" => 4, "1" => 2, "10" => 2}
    end
  end

  for format <- ["pax", "gnu"] do
    test "a path too long for a #{format} header is one entry, under its mount", %{dir: dir} do
      long = Enum.map_join(1..6, "/", fn i -> String.duplicate("#{i}", 60) end)
      files = [{"hiab/3/#{long}/file", "data"}]

      assert {:ok, index} = dir |> tar(files, unquote(format)) |> read(1000)
      assert {:ok, index} = TarIndex.finish(index)
      assert TarIndex.entries(index)["3"] == 8
    end
  end

  test "takes a file's size from its extended header", %{dir: _dir} do
    # What a file over 8 GB has: a size the plain field cannot hold.
    tar =
      header("x", 12) <>
        pad("12 size=600\n") <> header("0", 0) <> pad(:binary.copy("z", 600)) <> ending()

    assert {:ok, index} = read(tar, 100)
    assert {:ok, index} = TarIndex.finish(index)
    assert TarIndex.entries(index) == %{"0" => 1}
  end

  test "reads a size written in base 256" do
    block = header("0", 0)
    <<before::binary-size(124), _size::binary-size(12), rest::binary>> = block
    tar = sum(<<before::binary, 1::1, 600::95, rest::binary>>) <> pad(:binary.copy("z", 600))

    assert {:ok, index} = read(tar <> ending(), 512)
    assert {:ok, _index} = TarIndex.finish(index)
  end

  test "refuses a tar that stops anywhere before its end", %{dir: dir} do
    tar = tar(dir, @files)
    # `tar` pads its output to a record; the end marker is its first two empty blocks.
    contents = byte_size(String.trim_trailing(tar, <<0>>))

    for size <- [0, 100, 512, 1024, 2000, contents] do
      assert {:ok, index} = tar |> binary_part(0, size) |> read(512)
      assert TarIndex.finish(index) == {:error, :tar_incomplete}
    end
  end

  test "refuses a header that was altered", %{dir: dir} do
    <<first, rest::binary>> = tar(dir, @files)
    assert read(<<Bitwise.bxor(first, 1), rest::binary>>, 512) == {:error, :tar_malformed}
  end

  defp ending, do: :binary.copy(<<0>>, 1024)
  defp pad(data), do: data <> :binary.copy(<<0>>, rem(512 - rem(byte_size(data), 512), 512))

  defp header(type, size) do
    field = fn text, width -> text <> :binary.copy(<<0>>, width - byte_size(text)) end
    size = size |> Integer.to_string(8) |> String.pad_leading(11, "0")

    sum(
      field.("hiab/0/big", 100) <>
        field.("0000644", 8) <>
        field.("0000000", 8) <>
        field.("0000000", 8) <>
        field.(size, 12) <>
        field.("00000000000", 12) <> "        " <> type <> :binary.copy(<<0>>, 355)
    )
  end

  defp sum(<<before::binary-size(148), _sum::binary-size(8), rest::binary>>) do
    total = Enum.sum(:binary.bin_to_list(before <> "        " <> rest))
    octal = total |> Integer.to_string(8) |> String.pad_leading(6, "0")
    before <> octal <> <<0, 32>> <> rest
  end
end
