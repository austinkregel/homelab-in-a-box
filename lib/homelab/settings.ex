defmodule Homelab.Settings do
  @moduledoc """
  DB-backed system settings with an ETS cache layer.

  Secrets (OIDC client secret, registry tokens) are stored encrypted
  at rest. The ETS cache is invalidated via PubSub so all nodes
  see updates immediately.
  """

  import Ecto.Query
  alias Homelab.Repo
  alias Homelab.Settings.SystemSetting

  @cache_table :homelab_settings_cache
  @pubsub_topic "settings:invalidate"

  # What the cache has for a key that is not in the database. Pages ask for some of those at
  # every render.
  @missing :missing

  # --- Cache lifecycle ---

  def init_cache do
    case :ets.whereis(@cache_table) do
      :undefined ->
        try do
          :ets.new(@cache_table, [:named_table, :set, :public, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

      _ref ->
        :ok
    end

    :ok
  end

  def warm_cache do
    init_cache()

    list_all()
    |> Enum.each(fn setting ->
      :ets.insert(@cache_table, {setting.key, decode_value(setting)})
    end)
  end

  @doc """
  Clears the settings cache (creating the table if needed).

  Primarily for test isolation: the SQL sandbox rolls back the DB per test, but
  this ETS cache is a global table that does NOT roll back, so a prior test's
  cached values leak into the next one. After a reset, `get/2` falls through to
  the (sandboxed, clean) DB, making settings-derived config deterministic.
  """
  def reset_cache do
    init_cache()
    :ets.delete_all_objects(@cache_table)
    :ok
  end

  # --- Public API ---

  def get(key, default \\ nil) do
    init_cache()

    case :ets.lookup(@cache_table, key) do
      [{^key, @missing}] -> default
      [{^key, value}] -> value
      [] -> fetch_and_cache(key, default)
    end
  end

  def get!(key) do
    case get(key) do
      nil -> raise "Setting #{key} not found"
      value -> value
    end
  end

  @doc """
  Reads a setting from the ETS cache ONLY — never touches the DB. Returns
  `default` on a miss. Safe to call from hot paths and no-DB contexts; relies on
  `warm_cache/0` (run at boot) and `set/3` to keep the cache populated.
  """
  def get_cached(key, default \\ nil) do
    init_cache()

    case :ets.lookup(@cache_table, key) do
      [{^key, @missing}] -> default
      [{^key, value}] -> value
      [] -> default
    end
  end

  @doc """
  Writes one setting. `{:error, changeset}` when the write is refused; the changeset
  names the key (`describe_refusal/1`).
  """
  @spec set(String.t(), term(), keyword()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def set(key, value, opts \\ []) do
    with {:ok, setting} <- write(key, value, opts) do
      publish({:written, setting})
      {:ok, setting}
    end
  end

  @typedoc """
  One write for `put_all/1`: `{key, value}` or `{key, value, opts}` sets it, with `set/3`'s
  options, and `{:delete, key}` deletes it.
  """
  @type change ::
          {String.t(), term()} | {String.t(), term(), keyword()} | {:delete, String.t()}

  @doc """
  Makes every change in `changes`, or none of them: they run in one transaction, and the
  first write that is refused rolls all of them back and is returned as
  `{:error, changeset}`. The cache and the other nodes learn of the changes only once
  they are committed.
  """
  @spec put_all([change()]) :: :ok | {:error, Ecto.Changeset.t()}
  def put_all(changes) do
    case Repo.transaction(fn -> Enum.map(changes, &apply_or_rollback/1) end) do
      {:ok, done} ->
        Enum.each(done, &publish/1)
        :ok

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Which setting a refused write was for and why, as a sentence for the operator, from the
  changeset `set/3` or `put_all/1` returned.
  """
  @spec describe_refusal(Ecto.Changeset.t()) :: String.t()
  def describe_refusal(%Ecto.Changeset{} = changeset) do
    key = Ecto.Changeset.get_field(changeset, :key)
    "#{key} was refused: #{Homelab.ChangesetErrors.to_sentence(changeset)}."
  end

  def delete(key) do
    case Repo.get_by(SystemSetting, key: key) do
      nil ->
        :ok

      setting ->
        Repo.delete(setting)
        init_cache()
        :ets.delete(@cache_table, key)
        broadcast_invalidation(key)
        :ok
    end
  end

  @doc """
  All non-encrypted settings as a `%{key => value}` map. Encrypted secrets are
  excluded — they can't round-trip safely and must not leave the instance.
  """
  def export_all do
    SystemSetting
    |> where([s], s.encrypted == false)
    |> Repo.all()
    |> Map.new(fn s -> {s.key, s.value} end)
  end

  @doc "Removes a key from the ETS cache only (no DB write). For cache control/tests."
  def evict(key) do
    init_cache()
    :ets.delete(@cache_table, key)
    :ok
  end

  def all_by_category(category) do
    SystemSetting
    |> where([s], s.category == ^category)
    |> Repo.all()
    |> Enum.map(fn s -> {s.key, decode_value(s)} end)
    |> Map.new()
  end

  def setup_completed? do
    get("setup_completed") == "true"
  end

  def mark_setup_completed do
    set("setup_completed", "true", category: "system")
  end

  # --- PubSub ---

  def subscribe do
    Phoenix.PubSub.subscribe(Homelab.PubSub, @pubsub_topic)
  end

  defp broadcast_invalidation(key) do
    Phoenix.PubSub.broadcast(Homelab.PubSub, @pubsub_topic, {:setting_changed, key})
  end

  # --- Private ---

  defp list_all do
    Repo.all(SystemSetting)
  end

  defp write(key, value, opts) do
    category = Keyword.get(opts, :category, "general")
    encrypt? = Keyword.get(opts, :encrypt, false)

    stored_value = if encrypt?, do: encrypt(to_string(value)), else: to_string(value)

    attrs = %{key: key, value: stored_value, encrypted: encrypt?, category: category}

    case Repo.get_by(SystemSetting, key: key) do
      nil ->
        %SystemSetting{}
        |> SystemSetting.changeset(attrs)
        |> Repo.insert()

      existing ->
        existing
        |> SystemSetting.changeset(attrs)
        |> Repo.update()
    end
  end

  defp apply_or_rollback(change) do
    case apply_change(change) do
      {:ok, done} -> done
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp apply_change({:delete, key}) do
    case Repo.get_by(SystemSetting, key: key) do
      nil -> {:ok, {:deleted, key}}
      setting -> with {:ok, _deleted} <- Repo.delete(setting), do: {:ok, {:deleted, key}}
    end
  end

  defp apply_change({key, value}), do: apply_change({key, value, []})

  defp apply_change({key, value, opts}) do
    with {:ok, setting} <- write(key, value, opts), do: {:ok, {:written, setting}}
  end

  defp publish({:written, setting}) do
    init_cache()
    :ets.insert(@cache_table, {setting.key, decode_value(setting)})
    broadcast_invalidation(setting.key)
  end

  defp publish({:deleted, key}) do
    init_cache()
    :ets.delete(@cache_table, key)
    broadcast_invalidation(key)
  end

  # `insert_new`, for a write that was made since the read has put its own value in the cache.
  defp fetch_and_cache(key, default) do
    case Repo.get_by(SystemSetting, key: key) do
      nil ->
        :ets.insert_new(@cache_table, {key, @missing})
        default

      setting ->
        value = decode_value(setting)
        :ets.insert_new(@cache_table, {key, value})
        value
    end
  end

  defp decode_value(%SystemSetting{encrypted: true, value: value}) when is_binary(value) do
    decrypt(value)
  end

  defp decode_value(%SystemSetting{value: value}), do: value

  defp encrypt(plaintext), do: Homelab.Crypto.encrypt(plaintext)
  defp decrypt(encoded), do: Homelab.Crypto.decrypt(encoded)
end
