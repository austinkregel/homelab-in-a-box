defmodule Homelab.RekeyTest do
  # Moving everything encrypted from an old `secret_key_base` to the current one.
  # async: false, the tests change the application's `secret_key_base`.
  use Homelab.DataCase, async: false

  import ExUnit.CaptureIO
  import Homelab.Factory
  import Homelab.TestSecretKey, only: [forget_canary: 0, with_key: 2]

  alias Homelab.Crypto.KeyCheck
  alias Homelab.Crypto.Rekey
  alias Homelab.Crypto.StoredValues
  alias Homelab.Deployments.Releases
  alias Homelab.Settings

  @old_key String.duplicate("the-old-key-", 6)

  setup do
    on_exit(fn -> Settings.reset_cache() end)
    forget_canary()

    deployment = insert(:deployment)

    with_key(@old_key, fn ->
      KeyCheck.record!()
      {:ok, _} = Settings.set("oidc_client_secret", "oidc-s3cret", encrypt: true)
      Releases.put_secret(deployment.id, "DB_PASSWORD", "db-s3cret")
    end)

    Settings.reset_cache()

    {:ok, deployment: deployment}
  end

  test "the current key opens every setting, every password and the canary after it", ctx do
    assert_raise RuntimeError, fn -> KeyCheck.verify!() end

    output = capture_io(fn -> assert Rekey.run(@old_key) == {:ok, 3} end)

    assert output =~ "3 values"
    refute output =~ "s3cret"
    assert KeyCheck.verify!() == :ok
    assert Settings.get("oidc_client_secret") == "oidc-s3cret"
    assert Releases.decrypted_secrets(ctx.deployment.id) == %{"DB_PASSWORD" => "db-s3cret"}
  end

  test "values the current key already opens stay as they are" do
    {:ok, setting} = Settings.set("registry_token", "current", encrypt: true)

    capture_io(fn -> assert Rekey.run(@old_key) == {:ok, 3} end)

    assert Repo.reload!(setting).value == setting.value
  end

  test "a value neither key opens stops it, named, with nothing changed" do
    with_key("a-third-key", fn ->
      {:ok, _} = Settings.set("registry_token", "lost", encrypt: true)
    end)

    before = StoredValues.all()

    error = assert_raise RuntimeError, fn -> Rekey.run(@old_key) end

    assert error.message =~ "registry_token"
    refute error.message =~ "oidc_client_secret"
    refute error.message =~ @old_key
    assert StoredValues.all() == before
  end

  test "a wrong old key changes nothing and names what it does not open" do
    before = StoredValues.all()

    error = assert_raise RuntimeError, fn -> Rekey.run("not-the-old-key") end

    assert error.message =~ "oidc_client_secret"
    assert error.message =~ "DB_PASSWORD"
    refute error.message =~ "not-the-old-key"
    assert StoredValues.all() == before
  end

  test "a blank old key is refused" do
    assert_raise ArgumentError, ~r/old secret_key_base is blank/, fn -> Rekey.run(" ") end
  end
end
