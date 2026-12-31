defmodule Homelab.CryptoCanaryTest do
  # The key check a boot makes before it migrates or writes anything. async: false, the
  # tests change the application's `secret_key_base`.
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Homelab.TestSecretKey, only: [forget_canary: 0, with_key: 2]

  alias Homelab.Crypto
  alias Homelab.Crypto.KeyCheck
  alias Homelab.Deployments.Environment
  alias Homelab.MigrationRunner
  alias Homelab.Settings
  alias Homelab.Settings.SystemSetting
  alias Homelab.Stalwart.Password

  @other_key String.duplicate("another-key-", 6)

  setup do
    on_exit(fn -> Settings.reset_cache() end)
    forget_canary()
  end

  test "a first boot leaves a canary that the key opens" do
    assert MigrationRunner.start_link([]) == :ignore

    assert %SystemSetting{encrypted: true, value: value} = canary()
    assert {:ok, _} = Crypto.read(value)
  end

  test "a second boot with the same key keeps the canary it finds" do
    assert MigrationRunner.start_link([]) == :ignore
    before = canary()

    assert MigrationRunner.start_link([]) == :ignore
    assert canary() == before
  end

  test "a boot with another key stops, naming the cause and the re-key command" do
    assert MigrationRunner.start_link([]) == :ignore
    before = canary()

    error = with_key(@other_key, fn -> boot_error() end)

    assert error.message =~ "not the one this database was encrypted with"
    assert error.message =~ "Homelab.Crypto.Rekey.run("
    refute error.message =~ @other_key
    assert canary() == before
  end

  for blank <- [nil, "", "  "] do
    test "a boot with #{inspect(blank)} as the key stops, and writes no canary" do
      error = with_key(unquote(blank), fn -> boot_error() end)

      assert error.message =~ "secret_key_base is"
      assert canary() == nil
    end
  end

  describe "an install from before the canary" do
    test "gets one when the key opens what is stored" do
      {:ok, _} = Settings.set("oidc_client_secret", "s3cret", encrypt: true)

      assert MigrationRunner.start_link([]) == :ignore
      assert canary()
    end

    test "is refused when the key opens nothing that is stored" do
      {:ok, _} = Settings.set("oidc_client_secret", "s3cret", encrypt: true)

      error = with_key(@other_key, fn -> boot_error() end)

      assert error.message =~ "not the one this database was encrypted with"
      assert canary() == nil
    end

    test "starts once what a lost key encrypted is deleted, as the error says to" do
      deployment = insert(:deployment)

      with_key(@other_key, fn ->
        {:ok, _} = Settings.set("oidc_client_secret", "s3cret", encrypt: true)
        Environment.put_platform(deployment.id, "DB_PASSWORD", "s3cret")
        Password.create!(deployment.id, "admin")
      end)

      {:ok, _} = Settings.set("instance_name", "Kept")

      statements =
        for line <- String.split(boot_error().message, "\n"),
            statement = String.trim(line),
            String.starts_with?(statement, "DELETE FROM "),
            do: statement

      assert length(statements) == 3
      Enum.each(statements, &Repo.query!/1)

      assert MigrationRunner.start_link([]) == :ignore
      assert canary()
      assert Repo.get_by!(SystemSetting, key: "instance_name").value == "Kept"
      assert env_of(deployment) == %{}
    end

    test "is refused when only a deployment's password is stored, under another key" do
      deployment = insert(:deployment)
      Environment.put_platform(deployment.id, "DB_PASSWORD", "s3cret")

      error = with_key(@other_key, fn -> boot_error() end)

      assert error.message =~ "not the one this database was encrypted with"
      assert canary() == nil
    end

    # Only the key a value was encrypted with opens it, so one that opens shows the key is
    # right; the other was lost to an earlier change of key.
    test "gets one when the key opens one value of several" do
      with_key(@other_key, fn ->
        {:ok, _} = Settings.set("registry_token", "lost", encrypt: true)
      end)

      {:ok, _} = Settings.set("oidc_client_secret", "s3cret", encrypt: true)

      assert KeyCheck.verify!() == :ok
    end
  end

  defp boot_error, do: assert_raise(RuntimeError, fn -> MigrationRunner.start_link([]) end)

  defp canary, do: Repo.get_by(SystemSetting, key: KeyCheck.canary_key())
end
