defmodule Homelab.RefusedSettingWriteTest do
  @moduledoc """
  A settings write that is refused comes back as an error naming the setting, wherever it
  is made: `Settings.put_all/1` saves all of its changes or none, and the writers outside
  the LiveViews return or report the refusal instead of carrying on as if it had landed.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Homelab.Backups.Keys
  alias Homelab.BackupTarget
  alias Homelab.RefusedSettingWrites
  alias Homelab.Services.{ActivityLog, CertManager}
  alias Homelab.Settings

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Settings.reset_cache()
    on_exit(fn -> Settings.reset_cache() end)
    :ok
  end

  describe "Settings.put_all/1" do
    test "saves every change, deletes included, and caches them" do
      {:ok, _} = Settings.set("gone", "soon")

      assert :ok =
               Settings.put_all([
                 {"plain", "one"},
                 {"secret", "two", encrypt: true, category: "auth"},
                 {:delete, "gone"}
               ])

      assert Settings.get_cached("plain") == "one"
      assert Settings.get_cached("secret") == "two"
      assert Settings.get_cached("gone") == nil
      assert Repo.get_by(Settings.SystemSetting, key: "secret").encrypted
      assert Repo.get_by(Settings.SystemSetting, key: "gone") == nil
    end

    test "a refused change saves none of them, caches none of them, and names the key" do
      {:ok, _} = Settings.set("kept", "before")
      RefusedSettingWrites.refuse!(["second"])

      assert {:error, changeset} =
               Settings.put_all([{"first", "1"}, {"second", "2"}, {:delete, "kept"}])

      assert Settings.describe_refusal(changeset) ==
               "second was refused: Key has already been taken."

      assert Settings.get_cached("first") == nil
      assert Settings.get_cached("kept") == "before"
      assert Repo.get_by(Settings.SystemSetting, key: "first") == nil
      assert Repo.get_by(Settings.SystemSetting, key: "kept").value == "before"
    end
  end

  describe "Backups.Keys.mark_escrowed/0" do
    test "returns the refusal and records nothing" do
      BackupTarget.configure_local(daemon: false)
      RefusedSettingWrites.refuse!(["backup_recovery_key_escrowed"])

      assert {:error, changeset} = Keys.mark_escrowed()
      assert Settings.describe_refusal(changeset) =~ "backup_recovery_key_escrowed"
      refute Keys.escrowed?()
    end
  end

  describe "the TLS-enforcement latch" do
    setup do
      previous = Application.get_env(:homelab, :tls_probe_result, :healthy)
      Application.put_env(:homelab, :tls_probe_result, :healthy)
      on_exit(fn -> Application.put_env(:homelab, :tls_probe_result, previous) end)
      :ok
    end

    test "Infrastructure.enforce_tls/0 returns the refusal" do
      RefusedSettingWrites.refuse!(["tls_enforced"])

      assert {:error, changeset} = Homelab.Infrastructure.enforce_tls()
      assert Settings.describe_refusal(changeset) =~ "tls_enforced"
      refute Homelab.Infrastructure.tls_enforced?()
    end

    test "a pass whose latch write is refused reports it on the Activity feed" do
      RefusedSettingWrites.refuse!(["tls_enforced"])
      Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

      capture_log(fn ->
        pid = start_supervised!({CertManager, enabled: false, interval: :timer.hours(1)})
        send(pid, :check_certs)
        _ = :sys.get_state(pid)
      end)

      assert_received {:activity_event, %{level: :error, source: "tls", message: message}}
      assert message =~ "tls_enforced"
      assert message =~ "has already been taken"
      refute Homelab.Infrastructure.tls_enforced?()
    end
  end
end
