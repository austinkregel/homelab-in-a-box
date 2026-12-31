defmodule Homelab.Backups.ArchiveTest do
  use ExUnit.Case, async: true

  alias Homelab.Backups.{Archive, ReadError}
  alias Homelab.Backups.Targets.LocalDisk

  @master_key Base.decode16!("00112233445566778899AABBCCDDEEFF00112233445566778899AABBCCDDEEFF")

  setup do
    root = Path.join(System.tmp_dir!(), "hiab-archive-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    %{config: %{root: root}}
  end

  defp opts(extra \\ []), do: Keyword.merge([master_key: @master_key], extra)

  defp create(chunks, config, key, extra \\ []) do
    Archive.create(source(chunks), LocalDisk, config, key, opts(extra))
  end

  # The bytes to archive, given a chunk at a time the way the Docker client gives a
  # response body.
  defp source(chunks),
    do: fn acc, fun ->
      chunks |> List.wrap() |> Enum.reduce_while({:ok, acc}, &give(&1, &2, fun))
    end

  defp give(chunk, {:ok, acc}, fun) do
    case fun.(chunk, acc) do
      {:cont, acc} -> {:cont, {:ok, acc}}
      {:halt, reason} -> {:halt, {:error, reason}}
    end
  end

  defp read!(manifest, config) do
    {:ok, chunks} = Archive.read(manifest, LocalDisk, config, opts())
    chunks |> Enum.to_list() |> IO.iodata_to_binary()
  end

  defp frame_path(config, key, index) do
    Path.join([
      config.root,
      key,
      "frames",
      index |> Integer.to_string() |> String.pad_leading(8, "0")
    ])
  end

  # A HIAB restored from another's backup counts its runs on from the same number.
  test "two runs with the same number, in the same second, get different keys" do
    keys = for _ <- 1..3, do: Archive.new_key("notes", 7)

    assert keys == Enum.uniq(keys)
    for key <- keys, do: assert(key =~ ~r"^notes/\d{8}T\d{6}Z-7-[0-9a-f]{8}$")
  end

  describe "round trip" do
    test "gives back the bytes it was given, whatever chunks they came in", %{config: config} do
      chunks = for size <- [1, 70_000, 3, 16_384], do: :crypto.strong_rand_bytes(size)

      assert {:ok, manifest} = create(chunks, config, "vol/1", frame_size: 16_384)
      assert read!(manifest, config) == IO.iodata_to_binary(chunks)
      assert :ok = Archive.verify(manifest, LocalDisk, config, opts())
    end

    test "works uncompressed", %{config: config} do
      payload = :crypto.strong_rand_bytes(100_000)

      assert {:ok, manifest} = create(payload, config, "vol/raw", compression: :none)
      assert manifest.compression == :none
      assert read!(manifest, config) == payload
    end

    test "spans many frames when the frame size is small", %{config: config} do
      payload = :crypto.strong_rand_bytes(300_000)

      assert {:ok, manifest} =
               create(payload, config, "vol/framed", frame_size: 16_384, compression: :none)

      assert manifest.frames > 10
      assert read!(manifest, config) == payload
    end

    test "reads back with the manifest as the database returns it", %{config: config} do
      assert {:ok, manifest} = create("stored as json", config, "vol/json")
      stored = manifest |> Jason.encode!() |> Jason.decode!()

      assert read!(stored, config) == "stored as json"
    end
  end

  describe "manifest" do
    test "records both digests, sizes and the frame count", %{config: config} do
      payload = String.duplicate("compressible ", 5_000)

      assert {:ok, manifest} = create(payload, config, "vol/meta", frame_size: 32_768)

      assert Regex.match?(~r/^[0-9a-f]{64}$/, manifest.plaintext_sha256)
      assert Regex.match?(~r/^[0-9a-f]{64}$/, manifest.archive_sha256)
      assert manifest.plaintext_sha256 != manifest.archive_sha256
      assert manifest.plaintext_bytes == byte_size(payload)
      assert manifest.stored_bytes > 0
      assert manifest.frames >= 1
      assert manifest.key == "vol/meta"
    end

    test "gzip actually shrinks compressible data", %{config: config} do
      payload = String.duplicate("aaaaaaaaaa", 20_000)

      assert {:ok, zipped} = create(payload, config, "vol/z", compression: :gzip)
      assert {:ok, raw} = create(payload, config, "vol/r", compression: :none)

      assert zipped.stored_bytes < div(raw.stored_bytes, 5)
      assert zipped.plaintext_sha256 == raw.plaintext_sha256
    end

    test "names the key that wrote it", %{config: config} do
      assert {:ok, manifest} = create("x", config, "vol/fp")

      assert manifest.key_fingerprint ==
               Homelab.Backups.Keys.fingerprint_of(@master_key)
    end

    test "a fresh data key per archive, each wrapped to its own archive id", %{config: config} do
      assert {:ok, first} = create("x", config, "vol/k1")
      assert {:ok, second} = create("x", config, "vol/k2")

      assert first.wrapped_data_key != second.wrapped_data_key
      assert first.id != second.id

      # The archive id is the wrap's additional data, so a wrapped key lifted from one
      # manifest cannot be pasted into another.
      assert {:error, :key_mismatch} =
               Archive.unwrap_data_key(first.wrapped_data_key, second.id, @master_key)
    end
  end

  describe "integrity" do
    setup %{config: config} do
      payload = :crypto.strong_rand_bytes(120_000)

      {:ok, manifest} =
        create(payload, config, "vol/integrity", frame_size: 16_384, compression: :none)

      assert manifest.frames > 4
      %{manifest: manifest}
    end

    defp verify(manifest, config, opts \\ opts()),
      do: Archive.verify(manifest, LocalDisk, config, opts)

    test "a single flipped bit is rejected", %{manifest: manifest, config: config} do
      path = frame_path(config, manifest.key, 2)
      <<head::binary-40, byte, rest::binary>> = File.read!(path)
      File.write!(path, <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>)

      assert {:error, {:frame_tampered, 2}} = verify(manifest, config)
    end

    test "a truncated frame is rejected", %{manifest: manifest, config: config} do
      path = frame_path(config, manifest.key, 1)
      contents = File.read!(path)
      File.write!(path, binary_part(contents, 0, byte_size(contents) - 64))

      assert {:error, {:frame_truncated, 1}} = verify(manifest, config)
    end

    # Frames are sealed with their index as additional data, so swapping two of them
    # fails to open rather than silently producing scrambled bytes.
    test "reordered frames are rejected", %{manifest: manifest, config: config} do
      a = frame_path(config, manifest.key, 1)
      b = frame_path(config, manifest.key, 2)
      first = File.read!(a)
      File.write!(a, File.read!(b))
      File.write!(b, first)

      assert {:error, {:frame_out_of_order, 1, 2}} = verify(manifest, config)
    end

    test "a missing frame off the end is caught by the frame count", %{
      manifest: manifest,
      config: config
    } do
      File.rm!(frame_path(config, manifest.key, manifest.frames - 1))
      expected = manifest.frames

      assert {:error, {:frame_count_mismatch, ^expected, actual}} = verify(manifest, config)
      assert actual == expected - 1
    end

    test "the wrong master key cannot open it", %{manifest: manifest, config: config} do
      other = :crypto.strong_rand_bytes(32)

      assert {:error, :key_mismatch} = verify(manifest, config, master_key: other)
    end

    test "a manifest claiming the wrong digest is refused", %{manifest: manifest, config: config} do
      tampered = %{manifest | plaintext_sha256: String.duplicate("0", 64)}

      assert {:error, {:digest_mismatch, _, _}} = verify(tampered, config)
    end

    test "a compressed archive is checked the same way", %{config: config} do
      {:ok, manifest} = create(:crypto.strong_rand_bytes(50_000), config, "vol/zipped")

      path = frame_path(config, manifest.key, 0)
      <<head::binary-30, byte, rest::binary>> = File.read!(path)
      File.write!(path, <<head::binary, Bitwise.bxor(byte, 255), rest::binary>>)

      assert {:error, {:frame_tampered, 0}} = verify(manifest, config)
    end

    # A restore streams the bytes into an app's volumes, so it has to learn that they are
    # wrong before the stream ends, not from a stream that ends as if all were well.
    test "a consumer is never handed a normal end to a stream that is wrong", %{
      manifest: manifest,
      config: config
    } do
      tampered = %{manifest | plaintext_sha256: String.duplicate("0", 64)}
      assert {:ok, chunks} = Archive.read(tampered, LocalDisk, config, opts())

      assert_raise ReadError, fn -> Enum.each(chunks, fn _chunk -> :ok end) end
    end
  end

  describe "a source that fails" do
    test "fails the archive and leaves nothing on the destination", %{config: config} do
      source = fn acc, fun ->
        {:cont, _acc} = fun.(:crypto.strong_rand_bytes(50_000), acc)
        {:error, {:connection_error, :closed}}
      end

      assert {:error, {:connection_error, :closed}} =
               Archive.create(
                 source,
                 LocalDisk,
                 config,
                 "vol/cut",
                 opts(frame_size: 8_192, compression: :none)
               )

      assert {:ok, []} = LocalDisk.list(config, "")
    end

    test "is told to stop when the destination refuses a write", %{config: config} do
      test = self()

      source = fn acc, fun ->
        File.rm_rf!(Path.join(config.root, "vol/full.partial"))
        result = fun.(:crypto.strong_rand_bytes(20_000), acc)
        send(test, result)
        {:halt, reason} = result
        {:error, reason}
      end

      assert {:error, {:target_write_failed, _}} =
               Archive.create(source, LocalDisk, config, "vol/full", opts(frame_size: 8_192))

      assert_received {:halt, {:target_write_failed, _}}
    end
  end

  describe "memory" do
    # The property the 500 GB volume depends on: memory tracks the frame size, not the
    # volume size. Measured by sampling binary memory (where the payload actually
    # lives) while the archive runs, rather than reading it once afterwards, which
    # reports whatever the collector has not got to yet.
    @tag :memory
    test "writing holds a frame, not the volume", %{config: config} do
      {peak, manifest} =
        with_binary_memory_sampler(fn ->
          {:ok, manifest} =
            Archive.create(
              random_source(512, 64 * 1024),
              LocalDisk,
              config,
              "vol/mem",
              opts(frame_size: 64 * 1024, compression: :none)
            )

          manifest
        end)

      assert manifest.frames > 400

      # Anything that buffers the archive instead of streaming it lands near the 32 MB
      # payload and trips this by a wide margin.
      assert peak < 4 * 1024 * 1024,
             "binary memory peaked #{div(peak, 1024)} KiB archiving 32 MiB through 64 KiB frames"
    end

    @tag :memory
    test "reading holds a frame, not the volume", %{config: config} do
      {:ok, manifest} =
        Archive.create(
          random_source(512, 64 * 1024),
          LocalDisk,
          config,
          "vol/mem-read",
          opts(frame_size: 64 * 1024, compression: :none)
        )

      {peak, result} =
        with_binary_memory_sampler(fn ->
          Archive.verify(manifest, LocalDisk, config, opts())
        end)

      assert result == :ok
      assert peak < 4 * 1024 * 1024, "binary memory peaked #{div(peak, 1024)} KiB"
    end

    # One small frame of zeros inflates to tens of megabytes. A sparse database file is
    # mostly zeros, and at the default frame size its first frame would inflate to more
    # memory than the machine has.
    @tag :memory
    test "reading does not inflate a whole frame at once", %{config: config} do
      zeros = :binary.copy(<<0>>, 64 * 1024)

      source = fn acc, fun ->
        Enum.reduce(1..1024, {:ok, acc}, fn _, {:ok, acc} ->
          {:cont, acc} = fun.(zeros, acc)
          {:ok, acc}
        end)
      end

      {:ok, manifest} = Archive.create(source, LocalDisk, config, "vol/zeros", opts())
      assert manifest.frames == 1
      assert manifest.plaintext_bytes == 64 * 1024 * 1024

      {peak, result} =
        with_binary_memory_sampler(fn ->
          Archive.verify(manifest, LocalDisk, config, opts())
        end)

      assert result == :ok
      assert peak < 8 * 1024 * 1024, "binary memory peaked #{div(peak, 1024)} KiB"
    end
  end

  defp random_source(count, size) do
    fn acc, fun ->
      Enum.reduce(1..count, {:ok, acc}, fn _, {:ok, acc} ->
        {:cont, acc} = fun.(:crypto.strong_rand_bytes(size), acc)
        {:ok, acc}
      end)
    end
  end

  # Runs `fun` in its own process and samples the refc binaries THAT process holds.
  # `:erlang.memory(:binary)` is VM-wide, so with 128 async cases in flight it measures
  # the rest of the suite as much as the archive — which made this flake in a full run
  # while passing alone.
  defp with_binary_memory_sampler(fun) do
    owner = self()
    worker = spawn_link(fn -> send(owner, {:done, fun.()}) end)
    sampler = spawn_link(fn -> send(owner, {:sampled, sample_process_binaries(worker, 0)}) end)

    result =
      receive do
        {:done, result} -> result
      after
        60_000 -> flunk("archive did not finish")
      end

    send(sampler, :stop)

    receive do
      {:sampled, peak} -> {peak, result}
    after
      5_000 -> flunk("memory sampler did not report")
    end
  end

  defp sample_process_binaries(pid, peak) do
    receive do
      :stop -> peak
    after
      1 -> sample_process_binaries(pid, max(peak, process_binary_bytes(pid)))
    end
  end

  defp process_binary_bytes(pid) do
    case Process.info(pid, :binary) do
      {:binary, refs} -> Enum.reduce(refs, 0, fn {_id, size, _count}, acc -> acc + size end)
      _ -> 0
    end
  end
end
