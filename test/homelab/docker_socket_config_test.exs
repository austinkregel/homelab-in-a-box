defmodule Homelab.DockerSocketConfigTest do
  # The Docker socket the app talks to, as config/config.exs and config/runtime.exs
  # resolve it at boot: DOCKER_SOCKET whenever it is set, whatever BOOTSTRAP says, and
  # /var/run/docker.sock otherwise. The test environment has no socket at all.
  #
  # Reads both files with `Config.Reader` the way a boot does, for each environment.
  # BOOTSTRAP, DOCKER_SOCKET and the variables prod's runtime config requires are set
  # here and restored after, so the suite runs serially.
  use ExUnit.Case, async: false

  @config_dir Path.expand("../../config", __DIR__)

  @vars ~w(BOOTSTRAP DOCKER_SOCKET PHX_HOST SECRET_KEY_BASE HOMELAB_SECRETS_DIR
           DATABASE_URL OBAN_DATABASE_URL)

  @alt_socket "/run/alt/docker.sock"

  setup do
    previous = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    # What prod's runtime config requires to boot at all, so the socket is all that varies.
    # SECRET_KEY_BASE is given so nothing is written to a secrets directory.
    System.put_env(%{
      "PHX_HOST" => "homelab.example.test",
      "SECRET_KEY_BASE" => String.duplicate("a", 64),
      "HOMELAB_SECRETS_DIR" => System.tmp_dir!(),
      "DATABASE_URL" => "ecto://homelab:homelab@localhost/homelab",
      "OBAN_DATABASE_URL" => "ecto://homelab:homelab@localhost/homelab_oban"
    })

    :ok
  end

  for env <- [:prod, :dev], bootstrap <- [nil, "false", "true"] do
    describe "#{env} with BOOTSTRAP #{inspect(bootstrap)}" do
      setup do
        put_or_delete("BOOTSTRAP", unquote(bootstrap))
        :ok
      end

      test "uses DOCKER_SOCKET when it is set" do
        System.put_env("DOCKER_SOCKET", @alt_socket)

        assert docker_socket(unquote(env)) == @alt_socket
      end

      test "uses /var/run/docker.sock when DOCKER_SOCKET is unset" do
        System.delete_env("DOCKER_SOCKET")

        assert docker_socket(unquote(env)) == "/var/run/docker.sock"
      end

      test "stops the boot on a blank DOCKER_SOCKET, naming it" do
        for blank <- ["", "   "] do
          System.put_env("DOCKER_SOCKET", blank)

          error = assert_raise RuntimeError, fn -> docker_socket(unquote(env)) end
          assert error.message =~ "DOCKER_SOCKET"
        end
      end
    end
  end

  for bootstrap <- [nil, "false", "true"], socket <- [nil, @alt_socket, ""] do
    test "test with BOOTSTRAP #{inspect(bootstrap)} and DOCKER_SOCKET #{inspect(socket)} has no socket" do
      put_or_delete("BOOTSTRAP", unquote(bootstrap))
      put_or_delete("DOCKER_SOCKET", unquote(socket))

      assert docker_socket(:test) == nil
    end
  end

  defp docker_socket(env) do
    compile_time = Config.Reader.read!(Path.join(@config_dir, "config.exs"), env: env)
    runtime = Config.Reader.read!(Path.join(@config_dir, "runtime.exs"), env: env)

    Config.Reader.merge(compile_time, runtime)[:homelab][:docker_socket]
  end

  defp put_or_delete(name, nil), do: System.delete_env(name)
  defp put_or_delete(name, value), do: System.put_env(name, value)
end
