defmodule Homelab.Backups.Keys do
  @moduledoc """
  The operator's Recovery Key, and the subkeys backups derive from it.

  One secret is escrowed. Everything else is derived from it with HKDF, so the
  operator keeps a single string in a password manager and can rebuild an instance
  from nothing but that string and the bundle's location:

      Recovery Key
        |- HKDF("hiab:bundle:v1")   -> encrypts the instance bundle
        |- HKDF("hiab:backup:v1")   -> wraps each backup's own data key
        `- HKDF("hiab:manifest:v1") -> signs the manifests stored beside the archives

  Deliberately not keyed off `secret_key_base`. That key encrypts system settings
  and deployment secrets, so a shared root would mean losing it costs every backup
  as well, and escrowing it would hand out the key to every stored credential. The
  Recovery Key is independent, and `secret_key_base` travels *inside* the bundle
  this key protects.

  A key is made only for the first backup, or because the operator asked for one. Once a
  key has been in use, a missing one is an error and not a reason to make another: the
  backups there are, and the copy the operator stored, are the old one's.
  """

  import Ecto.Query

  alias Homelab.Backups.BackupJob
  alias Homelab.Backups.Instance
  alias Homelab.Repo
  alias Homelab.Settings

  @key_bytes 32
  @key_file "recovery_key"
  @escrow_setting "backup_recovery_key_escrowed"

  # What a confirmation was before it said which key it was of. HIAB made a new key then
  # when the old one's file was missing, so the one that is there now can be another.
  @some_key_confirmed "true"

  @bundle_info "hiab:bundle:v1"
  @backup_info "hiab:backup:v1"
  @manifest_info "hiab:manifest:v1"
  @fingerprint_info "hiab:fingerprint:v1"

  # Base32's alphabet is A-Z and 2-7, so a transcribed key has no 0/O or 1/I to
  # confuse. 32 bytes encode to 52 characters; 4 more carry the checksum.
  @encoded_length 52
  @checksum_length 4
  @group 4

  @typedoc """
  Why there is no key to use: `:absent` before there ever was one, `:recovery_key_missing`
  once there was, and `:recovery_key_unreadable` when there is a file and no key in it.
  """
  @type problem ::
          :absent | :recovery_key_missing | {:recovery_key_unreadable, File.posix() | atom()}

  @doc "What the key's file holds. Says `:absent` whether or not there ever was a key."
  @spec read() :: {:ok, binary()} | {:error, :absent | {:recovery_key_unreadable, atom()}}
  def read do
    with {:ok, contents} <- File.read(key_path()),
         {:ok, key} <- parse(contents) do
      {:ok, key}
    else
      {:error, reason} when reason in [:enoent, :enotdir] -> {:error, :absent}
      {:error, reason} -> {:error, {:recovery_key_unreadable, reason}}
    end
  end

  @doc "The key in use, or why there is none. Makes nothing."
  @spec current() :: {:ok, binary()} | {:error, problem()}
  def current do
    with {:error, :absent} <- read() do
      if used?(), do: {:error, :recovery_key_missing}, else: {:error, :absent}
    end
  end

  # Whether a key was confirmed or has sealed a backup.
  defp used? do
    Settings.get(@escrow_setting) != nil or
      Enum.any?([BackupJob, Instance.Backup], fn backups ->
        backups |> where([b], not is_nil(b.archive_key)) |> Repo.exists?()
      end)
  end

  @doc "The key to back an app up with: `current/0`, making one when there never was any."
  @spec for_backup() :: {:ok, binary()} | {:error, problem()}
  def for_backup do
    with {:error, :absent} <- current(), do: {:ok, ensure!()}
  end

  @doc """
  The key, made and persisted when there is no file for it.

  Raises when it cannot be persisted, because the backups under it could not be read after
  the next restart, and when there is a file that holds no key.
  """
  @spec ensure!() :: binary()
  def ensure! do
    alone(fn ->
      case read() do
        {:ok, key} -> key
        {:error, :absent} -> write!(:crypto.strong_rand_bytes(@key_bytes))
        {:error, {:recovery_key_unreadable, reason}} -> raise unreadable_message(reason)
      end
    end)
  end

  @doc """
  The operator's own request for a key. As `ensure!/0`, except that a file that holds no
  key is renamed, and kept, to make room for the new one.
  """
  @spec generate!() :: binary()
  def generate! do
    alone(fn ->
      with {:error, {:recovery_key_unreadable, _reason}} <- read() do
        stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")
        File.rename!(key_path(), "#{key_path()}.unreadable-#{stamp}")
      end
    end)

    ensure!()
  end

  # Two first backups at once would otherwise each make a key, and one be lost.
  defp alone(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])

  @doc "True once a Recovery Key exists on disk."
  @spec provisioned?() :: boolean()
  def provisioned?, do: match?({:ok, _}, read())

  @doc "The key the instance bundle is encrypted under."
  @spec bundle_key() :: binary()
  def bundle_key, do: bundle_key(fetch!())

  @doc """
  The bundle key for a Recovery Key held in hand rather than on disk.

  Restoring onto new hardware derives from a key the operator has just typed,
  before there is anything on disk to read one from.
  """
  @spec bundle_key(binary()) :: binary()
  def bundle_key(recovery_key) when byte_size(recovery_key) == @key_bytes,
    do: derive(recovery_key, @bundle_info)

  @doc "The key each backup's own data key is wrapped under."
  @spec backup_master_key() :: binary()
  def backup_master_key, do: backup_master_key(fetch!())

  @doc "The backup master key for a Recovery Key held in hand rather than on disk."
  @spec backup_master_key(binary()) :: binary()
  def backup_master_key(recovery_key) when byte_size(recovery_key) == @key_bytes,
    do: derive(recovery_key, @backup_info)

  @doc "The key the manifests at the destination are signed with."
  @spec manifest_key(binary()) :: binary()
  def manifest_key(recovery_key) when byte_size(recovery_key) == @key_bytes,
    do: derive(recovery_key, @manifest_info)

  @doc """
  A stable public identifier for the current key, recorded in every manifest.

  Lets the Backups page say an artifact was written under a key this instance no
  longer holds, at list time rather than part-way through a restore.
  """
  @spec fingerprint() :: String.t()
  def fingerprint, do: fingerprint_of(fetch!())

  @doc "The fingerprint of an arbitrary key, for checking a manifest against it."
  @spec fingerprint_of(binary()) :: String.t()
  def fingerprint_of(key) when byte_size(key) == @key_bytes do
    key
    |> derive(@fingerprint_info)
    |> binary_part(0, 8)
    |> Base.encode16(case: :lower)
  end

  @doc """
  The Recovery Key as the operator sees it: groups of four, checksummed.

  The checksum catches a transcription slip at the point it is typed, rather than
  as an undecryptable bundle during a recovery.
  """
  @spec format(binary()) :: String.t()
  def format(key) when byte_size(key) == @key_bytes do
    encoded = Base.encode32(key, padding: false)

    (encoded <> checksum(encoded))
    |> String.to_charlist()
    |> Enum.chunk_every(@group)
    |> Enum.map_join("-", &to_string/1)
  end

  @doc """
  Parses a key the operator typed back in, tolerating case, spaces and dashes.

  Returns `{:error, :checksum}` for a key that decodes but fails its checksum,
  which is the common case of one mistyped character and is worth saying plainly.
  """
  @spec parse(String.t()) :: {:ok, binary()} | {:error, :malformed | :checksum}
  def parse(input) when is_binary(input) do
    normalized = input |> String.upcase() |> String.replace(~r/[^A-Z2-7]/, "")

    if String.length(normalized) == @encoded_length + @checksum_length do
      {encoded, given} = String.split_at(normalized, @encoded_length)

      if Plug.Crypto.secure_compare(checksum(encoded), given) do
        decode(encoded)
      else
        {:error, :checksum}
      end
    else
      {:error, :malformed}
    end
  end

  def parse(_), do: {:error, :malformed}

  @doc """
  The key in use, if the operator has confirmed that this one is stored off this machine.
  What is recorded is the confirmed key's fingerprint, so another key in its place is not.
  `:recovery_key_confirm_again` is a confirmation that does not say which key it is of.
  """
  @spec confirmed() ::
          {:ok, binary()}
          | {:error,
             :recovery_key_not_stored
             | :recovery_key_confirm_again
             | :recovery_key_missing
             | {:recovery_key_unreadable, atom()}}
  def confirmed do
    case current() do
      {:ok, key} ->
        confirmed_as(key, Settings.get(@escrow_setting))

      {:error, :absent} ->
        {:error, :recovery_key_not_stored}

      error ->
        error
    end
  end

  defp confirmed_as(_key, @some_key_confirmed), do: {:error, :recovery_key_confirm_again}

  defp confirmed_as(key, fingerprint) do
    if fingerprint_of(key) == fingerprint,
      do: {:ok, key},
      else: {:error, :recovery_key_not_stored}
  end

  @doc "Whether `confirmed/0` has a key."
  @spec escrowed?() :: boolean()
  def escrowed?, do: match?({:ok, _}, confirmed())

  @doc "Why `confirmed/0` has no key, or nil when it has one."
  @spec unconfirmed() :: atom() | {:recovery_key_unreadable, atom()} | nil
  def unconfirmed do
    case confirmed() do
      {:ok, _key} -> nil
      {:error, reason} -> reason
    end
  end

  @doc "Whether a key HIAB knows was ever confirmed, this one or another."
  @spec ever_confirmed?() :: boolean()
  def ever_confirmed?, do: Settings.get(@escrow_setting) not in [nil, @some_key_confirmed]

  @doc """
  Records the operator's confirmation that the key in use is stored off this machine, and
  announces it as a change to HIAB's own backups (`Instance.topic/0`): it decides whether
  they are made, and whether an app is protected. `{:error, changeset}` when the write is
  refused.
  """
  @spec mark_escrowed() :: :ok | {:error, Ecto.Changeset.t() | problem()}
  def mark_escrowed do
    with {:ok, key} <- current(),
         {:ok, _setting} <-
           Settings.set(@escrow_setting, fingerprint_of(key), category: "backups"),
         do: Instance.announce_change()
  end

  @doc "Where the key is persisted. Honours HOMELAB_SECRETS_DIR like `runtime.exs`."
  @spec key_path() :: String.t()
  def key_path, do: Path.join(secrets_dir(), @key_file)

  # -- internals --

  # HKDF-Expand (RFC 5869). The Recovery Key is already 32 uniformly random bytes,
  # so it serves as the pseudorandom key directly and no extract step is needed.
  # One round suffices because the output is exactly one hash length.
  defp derive(key, info) do
    :crypto.mac(:hmac, :sha256, key, info <> <<1>>)
  end

  defp decode(encoded) do
    case Base.decode32(encoded, padding: false) do
      {:ok, key} when byte_size(key) == @key_bytes -> {:ok, key}
      _ -> {:error, :malformed}
    end
  end

  defp checksum(encoded) do
    :sha256
    |> :crypto.hash(encoded)
    |> Base.encode32(padding: false)
    |> binary_part(0, @checksum_length)
  end

  defp fetch! do
    case read() do
      {:ok, key} -> key
      {:error, :absent} -> raise "There is no recovery key at #{key_path()}."
      {:error, {:recovery_key_unreadable, reason}} -> raise unreadable_message(reason)
    end
  end

  defp unreadable_message(reason),
    do: "The recovery key at #{key_path()} cannot be read: #{inspect(reason)}."

  defp write!(key) do
    path = key_path()
    dir = Path.dirname(path)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, format(key), [:sync]),
         :ok <- File.chmod(path, 0o600) do
      key
    else
      {:error, reason} ->
        raise """
        Could not persist the backup Recovery Key to #{path} (#{:file.format_error(reason)}).

        Every backup and the instance bundle are encrypted under this key, and a key
        that is not persisted is gone at the next restart, taking every backup written
        under it with it. Mount the homelab-iab-secrets volume at #{dir}, or set
        HOMELAB_SECRETS_DIR to a durable directory, and start again.
        """
    end
  end

  defp secrets_dir, do: System.get_env("HOMELAB_SECRETS_DIR", "/run/secrets")
end
