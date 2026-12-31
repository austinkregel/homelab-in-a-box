defmodule Homelab.SecretKeyConfigTest do
  # Where a production boot takes `secret_key_base` from, as config/runtime.exs decides it.
  # It is the key every stored password is encrypted with, so a boot either uses the key
  # that was there or, when there never was one, makes and keeps one.
  #
  # Reads runtime.exs with `Config.Reader` the way a boot does. The variables it reads are
  # set here and restored after, so the suite runs serially.
  use ExUnit.Case, async: false

  @config_dir Path.expand("../../config", __DIR__)
  @vars ~w(BOOTSTRAP DATABASE_URL OBAN_DATABASE_URL PHX_HOST SECRET_KEY_BASE HOMELAB_SECRETS_DIR)

  setup do
    previous = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    Enum.each(@vars, &System.delete_env/1)

    dir = Path.join(System.tmp_dir!(), "hiab-secrets-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    System.put_env(%{"PHX_HOST" => "homelab.example.test", "HOMELAB_SECRETS_DIR" => dir})

    {:ok, path: Path.join(dir, "secret_key_base")}
  end

  test "with no key file, makes a key and keeps it", %{path: path} do
    key = secret_key_base()

    assert byte_size(key) == 64
    assert File.read!(path) == key
    assert secret_key_base() == key
  end

  test "uses the key in the file", %{path: path} do
    File.write!(path, "the-key-in-the-file\n")

    assert secret_key_base() == "the-key-in-the-file"
  end

  for {name, contents} <- [empty: "", blank: " \n"] do
    test "stops the boot on an #{name} key file, naming it and leaving it alone", %{path: path} do
      File.write!(path, unquote(contents))

      error = assert_raise RuntimeError, fn -> secret_key_base() end

      assert error.message =~ "#{path} is empty"
      assert File.read!(path) == unquote(contents)
    end
  end

  test "stops the boot when the key file is there and cannot be read", %{path: path} do
    File.mkdir_p!(path)

    error = assert_raise RuntimeError, fn -> secret_key_base() end

    assert error.message =~ "Could not read #{path}"
  end

  for blank <- ["", "  "] do
    test "stops the boot when SECRET_KEY_BASE is #{inspect(blank)}", %{path: path} do
      System.put_env("SECRET_KEY_BASE", unquote(blank))

      error = assert_raise RuntimeError, fn -> secret_key_base() end

      assert error.message =~ "SECRET_KEY_BASE is set but blank"
      refute File.exists?(path)
    end
  end

  defp secret_key_base do
    Config.Reader.read!(Path.join(@config_dir, "runtime.exs"), env: :prod)[:homelab][
      HomelabWeb.Endpoint
    ][:secret_key_base]
  end
end
