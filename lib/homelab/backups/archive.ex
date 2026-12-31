defmodule Homelab.Backups.Archive do
  @moduledoc """
  Turns a stream of bytes into one encrypted archive, and turns it back again.

      source -> gzip? -> frames -> AES-256-GCM -> target
        |                              |
        `- sha256(plaintext)           `- sha256(ciphertext)

  Every stage is a stream. Peak memory is one frame, whether the source is 200 MB or
  500 GB, which it has to be: the app runs under a 1 GB limit and the largest volume
  here is half a terabyte.

  The archive does not know what the bytes are. `Homelab.Backups.Contents` hands it the
  tar of an app's volumes and folders, and takes it back for a restore.

  ## The two digests

  `plaintext_sha256` is taken over the source's bytes *before* compression and
  encryption. It is the restore-correctness proof: reading recomputes it and raises
  rather than end the stream normally when the bytes are not the bytes that went in.

  `archive_sha256` is taken over the framed ciphertext. It lets a stored artifact be
  checked for rot or truncation without holding the key, which is what makes a cheap
  periodic check possible against storage that charges for reads.

  ## Frames

      frame := magic(4) | version(1) | index(u32) | length(u32) | tag(16) | ciphertext

  Each frame is sealed on its own with AES-256-GCM. The nonce is the frame index,
  which is safe because the data key is fresh for every archive and never reused. The
  additional data is `archive_id || index`, so a frame cannot be silently reordered,
  moved between archives, or spliced in from elsewhere — and a frame lost off the end
  is caught by the frame count in the manifest.

  One frame is also one S3 multipart part, so nothing downstream re-chunks.
  """

  alias Homelab.Backups.{Keys, ReadError, Target}

  @magic "HIAB"
  @version 1
  @tag_bytes 16
  @header_bytes 13

  # 64 MiB keeps a 640 GB volume inside S3's 10,000-part ceiling while staying far
  # below the container's memory limit. `frame_size` is an option so tests can use
  # tiny frames and so a volume larger than that can scale it up.
  @default_frame_size 64 * 1024 * 1024

  @enforce_keys [:id, :key, :data_key, :frame_size, :compression]
  defstruct [:id, :key, :data_key, :frame_size, :compression]

  @typedoc """
  Folds a function over the bytes to archive, the way
  `Homelab.Behaviours.DockerClient.get_stream/4` does: the function returns
  `{:cont, acc}` or `{:halt, reason}`, and the source `{:ok, acc}` once every byte has
  been given or `{:error, reason}`.
  """
  @type source :: (acc :: term(), (binary(), term() -> {:cont, term()} | {:halt, term()}) ->
                     {:ok, term()} | {:error, term()})

  @type manifest :: %{
          required(:id) => String.t(),
          required(:key) => String.t(),
          required(:version) => pos_integer(),
          required(:compression) => :gzip | :none,
          required(:frame_size) => pos_integer(),
          required(:frames) => non_neg_integer(),
          required(:plaintext_bytes) => non_neg_integer(),
          required(:stored_bytes) => non_neg_integer(),
          required(:plaintext_sha256) => String.t(),
          required(:archive_sha256) => String.t(),
          required(:wrapped_data_key) => String.t(),
          required(:key_fingerprint) => String.t()
        }

  @doc """
  A key for a new archive in `folder`, for the run `id`. Its time comes first, so listing a
  destination is chronological without the database.

  The random end is for another HIAB that writes to the same destination: one restored from
  the other's backup counts its runs on from the same number.
  """
  @spec new_key(String.t(), pos_integer()) :: String.t()
  def new_key(folder, id) do
    random = 4 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")
    Path.join(folder, "#{stamp}-#{id}-#{random}")
  end

  @doc """
  Archives everything `source` gives to `key` on `target`, returning the manifest. A
  source that fails leaves nothing on the target.

  The data key is fresh per archive and is returned wrapped under the backup master
  key, so rotating the master key rewrites a few hundred bytes per artifact rather
  than re-encrypting the data.

  Options: `:master_key`, which is required, `:frame_size`, `:compression` (`:gzip` |
  `:none`), and those of `c:Homelab.Backups.Target.open/3`.
  """
  @spec create(source(), module(), Target.config(), String.t(), keyword()) ::
          {:ok, manifest()} | {:error, term()}
  def create(source, target, config, key, opts) when is_function(source, 2) do
    master_key = Keyword.fetch!(opts, :master_key)

    archive = %__MODULE__{
      id: generate_id(),
      key: key,
      data_key: :crypto.strong_rand_bytes(32),
      frame_size: Keyword.get(opts, :frame_size, @default_frame_size),
      compression: Keyword.get(opts, :compression, :gzip)
    }

    case target.open(config, key, opts) do
      {:ok, handle} -> write_frames(archive, source, target, handle, master_key)
      {:error, reason} -> {:error, {:target_unavailable, reason}}
    end
  end

  defp write_frames(archive, source, target, handle, master_key) do
    state = %{
      handle: handle,
      buffer: <<>>,
      index: 0,
      plaintext: :crypto.hash_init(:sha256),
      archive: :crypto.hash_init(:sha256),
      plaintext_bytes: 0,
      stored_bytes: 0,
      compressor: open_compressor(archive.compression)
    }

    try do
      with {:ok, state} <- source.(state, &absorb(&1, archive, target, &2)),
           {:ok, state} <- flush_compressor(archive, target, state),
           {:ok, state} <- seal_buffer(archive, target, state, :final),
           {:ok, stored} <- target.close(state.handle) do
        {:ok, manifest(archive, state, stored, master_key)}
      else
        {:error, reason} ->
          target.abort(handle)
          {:error, reason}
      end
    rescue
      error ->
        target.abort(handle)
        {:error, {:archive_exception, Exception.message(error)}}
    after
      close_compressor(state.compressor)
    end
  end

  # -- framing --

  defp absorb(chunk, archive, target, state) do
    state = %{
      state
      | plaintext: :crypto.hash_update(state.plaintext, chunk),
        plaintext_bytes: state.plaintext_bytes + byte_size(chunk)
    }

    compressed = compress(state.compressor, chunk)
    buffer = state.buffer <> compressed

    case seal_buffer(archive, target, %{state | buffer: buffer}, :while_full) do
      {:ok, state} -> {:cont, state}
      {:error, reason} -> {:halt, reason}
    end
  end

  # `:while_full` emits only whole frames, so every frame but the last is exactly
  # `frame_size`. `:final` emits whatever is left, including nothing at all for an
  # empty source — an archive with zero frames is still a valid archive.
  defp seal_buffer(archive, target, state, mode) do
    cond do
      byte_size(state.buffer) >= archive.frame_size ->
        <<plain::binary-size(archive.frame_size), rest::binary>> = state.buffer

        # `rest` is a sub-binary of the buffer, and a sub-binary keeps its whole parent
        # alive. Carrying it forward retains every buffer this archive ever built, so
        # memory tracked the volume rather than the frame. Copying it frees the parent.
        rest = :binary.copy(rest)

        case emit(archive, target, state, plain) do
          {:ok, state} -> seal_buffer(archive, target, %{state | buffer: rest}, mode)
          {:error, reason} -> {:error, reason}
        end

      mode == :final and state.buffer != <<>> ->
        case emit(archive, target, state, state.buffer) do
          {:ok, state} -> {:ok, %{state | buffer: <<>>}}
          {:error, reason} -> {:error, reason}
        end

      true ->
        {:ok, state}
    end
  end

  defp emit(archive, target, state, plain) do
    frame = seal(archive, state.index, plain)

    case target.write(state.handle, frame) do
      {:ok, handle} ->
        # Frames are refc binaries, freed only when this process collects. Sealing and
        # writing allocates almost nothing on the process heap, so nothing prompts a
        # collection and every frame stays resident — 41 MB for a 32 MB volume when
        # measured. One collection per frame is negligible beside encrypting 64 MiB.
        :erlang.garbage_collect()

        {:ok,
         %{
           state
           | handle: handle,
             index: state.index + 1,
             archive: :crypto.hash_update(state.archive, frame),
             stored_bytes: state.stored_bytes + byte_size(frame)
         }}

      {:error, reason} ->
        {:error, {:target_write_failed, reason}}
    end
  end

  defp seal(archive, index, plain) do
    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        archive.data_key,
        nonce(index),
        plain,
        aad(archive.id, index),
        true
      )

    header(index, byte_size(plain))
    |> Kernel.<>(tag)
    |> Kernel.<>(ciphertext)
  end

  defp header(index, length),
    do: <<@magic, @version::8, index::unsigned-big-32, length::unsigned-big-32>>

  defp nonce(index), do: <<0::size(64), index::unsigned-big-32>>

  defp aad(id, index), do: id <> <<index::unsigned-big-32>>

  # -- compression --

  # windowBits 31 is deflate's 15 plus 16, which asks zlib for a gzip wrapper, so the
  # payload under the encryption is an ordinary .tar.gz.
  defp open_compressor(:none), do: nil

  defp open_compressor(:gzip) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, 1, :deflated, 31, 8, :default)
    z
  end

  defp compress(nil, chunk), do: chunk
  defp compress(z, chunk), do: z |> :zlib.deflate(chunk) |> IO.iodata_to_binary()

  defp flush_compressor(_archive, _target, %{compressor: nil} = state), do: {:ok, state}

  defp flush_compressor(archive, target, state) do
    tail = state.compressor |> :zlib.deflate(<<>>, :finish) |> IO.iodata_to_binary()
    seal_buffer(archive, target, %{state | buffer: state.buffer <> tail}, :while_full)
  end

  defp close_compressor(nil), do: :ok

  defp close_compressor(z) do
    :zlib.deflateEnd(z)
    :zlib.close(z)
    :ok
  rescue
    ErlangError -> :ok
  end

  # -- manifest --

  defp manifest(archive, state, stored, master_key) do
    %{
      id: archive.id,
      key: archive.key,
      version: @version,
      compression: archive.compression,
      frame_size: archive.frame_size,
      frames: state.index,
      plaintext_bytes: state.plaintext_bytes,
      stored_bytes: state.stored_bytes,
      plaintext_sha256: finish_hash(state.plaintext),
      archive_sha256: finish_hash(state.archive),
      wrapped_data_key: wrap_data_key(archive, master_key),
      key_fingerprint: Keys.fingerprint_of(master_key),
      target_metadata: stored
    }
  end

  @doc """
  Whether a manifest that was stored as JSON has all that reading its archive takes.
  `{:manifest_damaged, field}` names what is missing or is no value of that field, and a
  manifest of a later form than this module writes is `{:manifest_newer, version}`.
  """
  @spec check_manifest(map()) :: :ok | {:error, term()}
  def check_manifest(%{"version" => version}) when is_integer(version) and version > @version,
    do: {:error, {:manifest_newer, version}}

  def check_manifest(%{} = manifest) do
    count? = &(is_integer(&1) and &1 >= 0)

    checks = [
      {"id", &is_binary/1},
      {"key", &is_binary/1},
      {"version", &(&1 == @version)},
      {"compression", &(&1 in ["gzip", "none"])},
      {"frame_size", &(is_integer(&1) and &1 > 0)},
      {"frames", count?},
      {"plaintext_bytes", count?},
      {"stored_bytes", count?},
      {"plaintext_sha256", &is_binary/1},
      {"archive_sha256", &is_binary/1},
      {"wrapped_data_key", &is_binary/1},
      {"key_fingerprint", &is_binary/1}
    ]

    case Enum.find(checks, fn {field, valid?} -> not valid?.(manifest[field]) end) do
      nil -> :ok
      {field, _valid?} -> {:error, {:manifest_damaged, field}}
    end
  end

  defp finish_hash(state), do: state |> :crypto.hash_final() |> Base.encode16(case: :lower)

  # The data key is wrapped under the master key with the archive id as additional
  # data, so a wrapped key lifted from one manifest cannot be pasted into another.
  defp wrap_data_key(archive, master_key) do
    iv = :crypto.strong_rand_bytes(12)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        master_key,
        iv,
        archive.data_key,
        archive.id,
        true
      )

    Base.encode64(iv <> tag <> ciphertext)
  end

  @doc false
  @spec unwrap_data_key(String.t(), String.t(), binary()) ::
          {:ok, binary()} | {:error, :key_mismatch | :malformed}
  def unwrap_data_key(wrapped, archive_id, master_key) do
    with {:ok, decoded} <- Base.decode64(wrapped),
         <<iv::binary-12, tag::binary-16, ciphertext::binary>> <- decoded do
      case :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             master_key,
             iv,
             ciphertext,
             archive_id,
             tag,
             false
           ) do
        key when is_binary(key) -> {:ok, key}
        :error -> {:error, :key_mismatch}
      end
    else
      _ -> {:error, :malformed}
    end
  end

  defp generate_id, do: 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  # -- reading back --

  @doc """
  The bytes the archive was made from, as a stream that decrypts and checks each frame
  as it is read.

  The stream raises `Homelab.Backups.ReadError` at the first frame that does not open,
  and at its end when the archive is short or its bytes are not the ones that went in.
  A consumer that reaches the end without an exception has had exactly what was backed
  up; one that does not must discard what it was given.
  """
  @spec read(manifest(), module(), Target.config(), keyword()) ::
          {:ok, Enumerable.t()} | {:error, term()}
  def read(manifest, target, config, opts \\ []) do
    id = fetch(manifest, :id)

    with {:ok, master_key} <- master_key(opts),
         {:ok, data_key} <- unwrap_data_key(fetch(manifest, :wrapped_data_key), id, master_key),
         {:ok, frames} <- open_read(target, config, manifest, opts) do
      {:ok,
       frames
       |> decrypted(id, data_key, fetch(manifest, :frames))
       |> decompressed(manifest |> fetch(:compression) |> normalize_compression())
       |> digested(fetch(manifest, :plaintext_sha256))}
    end
  end

  # The backups of apps, unless the caller has the key of something else.
  defp master_key(opts) do
    with :error <- Keyword.fetch(opts, :master_key),
         {:ok, key} <- Keys.current() do
      {:ok, Keys.backup_master_key(key)}
    else
      {:ok, master_key} -> {:ok, master_key}
      {:error, :absent} -> {:error, :recovery_key_missing}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Reads the whole archive back and checks everything, keeping nothing: the deep
  verification the Backups page reports, and what a restore does before it touches an
  app.
  """
  @spec verify(manifest(), module(), Target.config(), keyword()) :: :ok | {:error, term()}
  def verify(manifest, target, config, opts \\ []) do
    with {:ok, chunks} <- read(manifest, target, config, opts), do: Stream.run(chunks)
  rescue
    error in ReadError -> {:error, error.reason}
    error -> {:error, {:archive_exception, Exception.message(error)}}
  end

  # A target that stores the archive as one object (S3) has to know where the frame
  # boundaries fall to hand them back, and only the manifest knows. One that stores a
  # frame per file (local disk) ignores it.
  defp open_read(target, config, manifest, opts) do
    key = fetch(manifest, :key)
    opts = Keyword.put_new(opts, :frame_size, fetch(manifest, :frame_size))

    case target.read_stream(config, key, opts) do
      {:ok, stream} -> {:ok, stream}
      {:error, reason} -> {:error, {:target_unavailable, reason}}
    end
  end

  # The frame count is checked here, before the digest: a missing frame off the end also
  # fails the digest, and "the archive is short" is the more useful answer.
  defp decrypted(frames, id, data_key, expected) do
    Stream.transform(
      frames,
      fn -> 0 end,
      fn frame, index ->
        case open_frame(frame, id, data_key, index) do
          {:ok, plain} -> {[plain], index + 1}
          {:error, reason} -> raise ReadError, reason: reason
        end
      end,
      fn
        ^expected -> {[], expected}
        actual -> raise ReadError, reason: {:frame_count_mismatch, expected, actual}
      end,
      fn _index -> :ok end
    )
  end

  defp decompressed(chunks, :none), do: chunks

  defp decompressed(chunks, :gzip) do
    Stream.transform(
      chunks,
      fn ->
        z = :zlib.open()
        :ok = :zlib.inflateInit(z, 31)
        z
      end,
      fn chunk, z -> {inflated(z, chunk), z} end,
      fn z -> :zlib.close(z) end
    )
  end

  # A frame of zeros inflates to about a thousand times its size, so it is inflated a
  # piece at a time rather than all at once.
  defp inflated(z, chunk) do
    Stream.unfold({:inflate, chunk}, fn
      :done ->
        nil

      {:inflate, input} ->
        case :zlib.safeInflate(z, input) do
          {:continue, output} -> {IO.iodata_to_binary(output), {:inflate, []}}
          {:finished, output} -> {IO.iodata_to_binary(output), :done}
        end
    end)
  end

  defp digested(chunks, expected) do
    Stream.transform(
      chunks,
      fn -> :crypto.hash_init(:sha256) end,
      fn chunk, hash -> {[chunk], :crypto.hash_update(hash, chunk)} end,
      fn hash ->
        case finish_hash(hash) do
          ^expected -> {[], hash}
          actual -> raise ReadError, reason: {:digest_mismatch, expected, actual}
        end
      end,
      fn _hash -> :ok end
    )
  end

  # A frame is rejected for the wrong index as firmly as for a bad tag: the index is
  # in the additional data, so a reordered or spliced frame fails to open at all.
  defp open_frame(frame, id, data_key, expected_index) do
    case frame do
      <<@magic, @version::8, index::unsigned-big-32, length::unsigned-big-32,
        tag::binary-size(@tag_bytes), ciphertext::binary>> ->
        cond do
          index != expected_index ->
            {:error, {:frame_out_of_order, expected_index, index}}

          byte_size(ciphertext) != length ->
            {:error, {:frame_truncated, index}}

          true ->
            decrypt_frame(id, data_key, index, ciphertext, tag)
        end

      _ ->
        {:error, {:frame_malformed, expected_index}}
    end
  end

  defp decrypt_frame(id, data_key, index, ciphertext, tag) do
    case :crypto.crypto_one_time_aead(
           :aes_256_gcm,
           data_key,
           nonce(index),
           ciphertext,
           aad(id, index),
           tag,
           false
         ) do
      plain when is_binary(plain) -> {:ok, plain}
      :error -> {:error, {:frame_tampered, index}}
    end
  end

  defp normalize_compression(value) when value in [:gzip, :none], do: value
  defp normalize_compression("gzip"), do: :gzip
  defp normalize_compression("none"), do: :none

  # Manifests come back from JSON with string keys, and from `create/5` with atoms.
  defp fetch(manifest, key) do
    case Map.fetch(manifest, key) do
      {:ok, value} -> value
      :error -> Map.fetch!(manifest, Atom.to_string(key))
    end
  end

  @doc "Bytes of framing overhead per frame, for sizing and for tests."
  def frame_overhead, do: @header_bytes + @tag_bytes

  @doc "The default frame size, also the default S3 part size."
  def default_frame_size, do: @default_frame_size
end
