defmodule Homelab.Repo.RecordConfirmedRecoveryKeyMigrationTest do
  @moduledoc """
  An install that confirmed its recovery key before the confirmation said which key keeps
  it, for the key that is there.
  """
  use Homelab.DataCase, async: false

  alias Ecto.Migration.Runner
  alias Homelab.Backups.Keys
  alias Homelab.BackupTarget
  alias Homelab.Repo
  alias Homelab.Settings

  @path "priv/repo/migrations/20261231083936_record_confirmed_recovery_key.exs"
  @migration Homelab.Repo.Migrations.RecordConfirmedRecoveryKey
  @setting "backup_recovery_key_escrowed"

  setup_all do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(Path.expand(@path, File.cwd!()))
    :ok
  end

  setup do
    BackupTarget.configure_local(daemon: false)
    on_exit(fn -> Settings.evict(@setting) end)
  end

  defp migrate do
    Runner.run(Repo, [], 1, @migration, :forward, :up, :up, log: false)
    Settings.evict(@setting)
  end

  test "the key that is there is the one that was confirmed" do
    {:ok, _} = Settings.set(@setting, "true")
    refute Keys.escrowed?()

    migrate()

    assert Settings.get(@setting) == Keys.fingerprint()
    assert Keys.escrowed?()
  end

  test "with no key there none is confirmed, and none is made" do
    {:ok, _} = Settings.set(@setting, "true")
    File.rm!(Keys.key_path())

    migrate()

    refute Keys.escrowed?()
    assert Keys.for_backup() == {:error, :recovery_key_missing}
  end

  test "with a key that cannot be read none is confirmed" do
    {:ok, _} = Settings.set(@setting, "true")
    File.write!(Keys.key_path(), "half a k")

    migrate()

    refute Keys.escrowed?()
    assert Keys.for_backup() == {:error, {:recovery_key_unreadable, :malformed}}
  end

  test "an install that never confirmed one still has not" do
    migrate()

    assert Settings.get(@setting) == nil
    refute Keys.ever_confirmed?()
  end
end
