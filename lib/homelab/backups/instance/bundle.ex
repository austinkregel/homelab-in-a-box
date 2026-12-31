defmodule Homelab.Backups.Instance.Bundle do
  @moduledoc """
  What is inside a backup of HIAB itself, as one tar:

    * `homelab.json` - what made the backup, for a restore to decide whether it can read it
      (`t:about/0`);
    * `secret_key_base` - the key the passwords in the database are encrypted with;
    * `database.dump` - `pg_dump`'s custom format.

  The two small files come first, so a restore has read them before the dump arrives.
  """

  alias Homelab.Backups.TarIndex

  @block 512
  @about "homelab.json"
  @secret "secret_key_base"

  # Far more than the two small files and their headers take.
  @max_head 1024 * 1024

  @typedoc """
  `hiab_version` and `newest_migration` say how new the HIAB that made the backup is,
  `postgres_major` and `timescaledb` what server its database was on, and `backup_id` its
  own row in that database.
  """
  @type about :: %{String.t() => term()}

  @doc "Puts the two small files in front of `dump`, an archive source that gives a tar."
  def source(about, secret_key_base, dump) do
    head = head([{@about, Jason.encode!(about)}, {@secret, secret_key_base}])

    fn acc, fun ->
      case fun.(head, acc) do
        {:cont, acc} -> dump.(acc, fun)
        {:halt, reason} -> {:error, reason}
      end
    end
  end

  # The tar is read back before it is closed, which is what would write its end marker:
  # the dump's tar carries on from here and has its own.
  defp head(files) do
    {:ok, memory} = :file.open(<<>>, [:ram, :binary, :read, :write])

    try do
      {:ok, tar} = :erl_tar.init(memory, :write, &in_memory/2)

      for {name, contents} <- files,
          do: :ok = :erl_tar.add(tar, contents, String.to_charlist(name), mode: 0o600)

      {:ok, size} = :file.position(memory, :cur)
      {:ok, bytes} = :file.pread(memory, 0, size)
      bytes
    after
      :file.close(memory)
    end
  end

  defp in_memory(:write, {memory, bytes}), do: :file.write(memory, bytes)
  defp in_memory(:position, {memory, at}), do: :file.position(memory, at)

  @doc """
  Reads a backup's whole tar and returns what the two small files say, with `:head_bytes`,
  how much of the tar they take. A tar that is not one this module made is an error.
  """
  @spec read(Enumerable.t()) ::
          {:ok, %{about: about(), secret_key_base: String.t(), head_bytes: pos_integer()}}
          | {:error, term()}
  def read(chunks) do
    {head, index} =
      Enum.reduce(chunks, {<<>>, {:ok, TarIndex.new()}}, fn chunk, {head, index} ->
        head = if byte_size(head) < @max_head, do: head <> chunk, else: head
        {head, with({:ok, tar} <- index, do: TarIndex.feed(tar, chunk))}
      end)

    with {:ok, tar} <- index,
         {:ok, _whole} <- TarIndex.finish(tar),
         {:ok, about, rest} <- entry(head, @about),
         {:ok, secret, rest} <- entry(rest, @secret),
         {:ok, about} <- Jason.decode(about) do
      {:ok,
       %{
         about: about,
         secret_key_base: secret,
         head_bytes: byte_size(head) - byte_size(rest)
       }}
    else
      _ -> {:error, :not_an_instance_backup}
    end
  end

  # The entry at the start of `tar`, which has to be `name`, and the tar after it.
  defp entry(<<header::binary-size(@block), rest::binary>>, name) do
    with ^name <- field(header, 0, 100),
         {size, ""} <- header |> field(124, 12) |> String.trim() |> Integer.parse(8),
         padded = div(size + @block - 1, @block) * @block,
         <<entry::binary-size(padded), rest::binary>> <- rest do
      {:ok, binary_part(entry, 0, size), rest}
    else
      _ -> :error
    end
  end

  defp entry(_short, _name), do: :error

  defp field(header, at, size),
    do: header |> binary_part(at, size) |> :binary.split(<<0>>) |> hd()

  @doc "The tar of the dump alone: `chunks` without their first `head_bytes`."
  def dump_tar(chunks, head_bytes) do
    Stream.transform(chunks, head_bytes, fn
      chunk, 0 -> {[chunk], 0}
      chunk, left when byte_size(chunk) <= left -> {[], left - byte_size(chunk)}
      chunk, left -> {[binary_part(chunk, left, byte_size(chunk) - left)], 0}
    end)
  end
end
