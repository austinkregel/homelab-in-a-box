defmodule Homelab.DatabaseConfigTest do
  # Which database the app uses, as config/runtime.exs decides it at boot: the one named
  # by DATABASE_URL when it is set, the app's own Postgres when it is not, and a refused
  # boot for a leftover BOOTSTRAP. Dev and test keep their compile-time databases.
  #
  # Reads runtime.exs with `Config.Reader` the way a boot does. The variables it reads are
  # set here and restored after, so the suite runs serially.
  use ExUnit.Case, async: false

  @config_dir Path.expand("../../config", __DIR__)

  @vars ~w(BOOTSTRAP DATABASE_URL OBAN_DATABASE_URL PHX_HOST SECRET_KEY_BASE
           HOMELAB_SECRETS_DIR ECTO_IPV6)

  @app_url "ecto://homelab:secret@db.example.test/homelab"
  @oban_url "ecto://homelab:secret@db.example.test/homelab_oban"

  setup do
    previous = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    Enum.each(@vars, &System.delete_env/1)

    # What prod's runtime config requires besides the database. SECRET_KEY_BASE is given
    # so nothing is written to a secrets directory.
    System.put_env(%{
      "PHX_HOST" => "homelab.example.test",
      "SECRET_KEY_BASE" => String.duplicate("a", 64),
      "HOMELAB_SECRETS_DIR" => System.tmp_dir!()
    })

    :ok
  end

  describe "prod with DATABASE_URL set" do
    test "uses the databases it names and does not provision its own" do
      System.put_env("DATABASE_URL", @app_url)
      System.put_env("OBAN_DATABASE_URL", @oban_url)

      config = runtime(:prod)[:homelab]

      assert config[Homelab.Repo][:url] == @app_url
      assert config[Homelab.ObanRepo][:url] == @oban_url
      refute config[:provision_database]
    end

    test "stops the boot without OBAN_DATABASE_URL, naming it" do
      System.put_env("DATABASE_URL", @app_url)

      error = assert_raise RuntimeError, fn -> runtime(:prod) end

      assert error.message =~ "OBAN_DATABASE_URL is missing"
    end

    test "stops the boot on a blank DATABASE_URL, naming it" do
      for blank <- ["", "  "] do
        System.put_env("DATABASE_URL", blank)
        System.put_env("OBAN_DATABASE_URL", @oban_url)

        error = assert_raise RuntimeError, fn -> runtime(:prod) end

        assert error.message =~ "DATABASE_URL is set but blank"
      end
    end
  end

  describe "prod with DATABASE_URL unset" do
    test "provisions its own Postgres and configures neither repo from the environment" do
      config = runtime(:prod)[:homelab]

      assert config[:provision_database] == true
      assert config[Homelab.Repo] == nil
      assert config[Homelab.ObanRepo] == nil
    end

    test "stops the boot when only OBAN_DATABASE_URL is set, rather than ignore it" do
      System.put_env("OBAN_DATABASE_URL", @oban_url)

      error = assert_raise RuntimeError, fn -> runtime(:prod) end

      assert error.message =~ "OBAN_DATABASE_URL is set but DATABASE_URL is not"
    end
  end

  describe "a leftover BOOTSTRAP in prod" do
    for value <- ["true", "false", "1", ""], database_url? <- [true, false] do
      test "stops the boot for BOOTSTRAP=#{inspect(value)} with DATABASE_URL #{if database_url?, do: "set", else: "unset"}" do
        System.put_env("BOOTSTRAP", unquote(value))

        if unquote(database_url?) do
          System.put_env("DATABASE_URL", @app_url)
          System.put_env("OBAN_DATABASE_URL", @oban_url)
        end

        error = assert_raise RuntimeError, fn -> runtime(:prod) end

        assert error.message =~ "BOOTSTRAP is set, and it no longer does anything"
        assert error.message =~ "DATABASE_URL"
      end
    end
  end

  describe "dev and test" do
    for env <- [:dev, :test] do
      test "#{env} with DATABASE_URL unset keeps its own database and does not provision" do
        config = runtime(unquote(env))[:homelab]

        refute config[:provision_database]
      end

      test "#{env} ignores a leftover BOOTSTRAP" do
        System.put_env("BOOTSTRAP", "true")

        refute runtime(unquote(env))[:homelab][:provision_database]
      end
    end
  end

  describe "the dev stack" do
    setup do
      previous =
        Map.new(
          ~w(DB_HOST DB_PORT DB_OBAN_HOST DB_OBAN_PORT HOMELAB_DEV_LISTEN_ALL),
          &{&1, System.get_env(&1)}
        )

      Enum.each(previous, fn {name, _} -> System.delete_env(name) end)

      on_exit(fn ->
        Enum.each(previous, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)
      end)
    end

    test "reaches the compose databases on localhost when nothing is set" do
      config = dev()[:homelab]

      assert {config[Homelab.Repo][:hostname], config[Homelab.Repo][:port]} == {"localhost", 5433}

      assert {config[Homelab.ObanRepo][:hostname], config[Homelab.ObanRepo][:port]} ==
               {"localhost", 5434}
    end

    test "reaches them by the host and ports DB_HOST, DB_PORT, DB_OBAN_HOST and DB_OBAN_PORT name" do
      System.put_env(%{
        "DB_HOST" => "postgres",
        "DB_PORT" => "5432",
        "DB_OBAN_HOST" => "oban-postgres",
        "DB_OBAN_PORT" => "5432"
      })

      config = dev()[:homelab]

      assert {config[Homelab.Repo][:hostname], config[Homelab.Repo][:port]} == {"postgres", 5432}

      assert {config[Homelab.ObanRepo][:hostname], config[Homelab.ObanRepo][:port]} ==
               {"oban-postgres", 5432}
    end

    test "listens on loopback unless HOMELAB_DEV_LISTEN_ALL is true" do
      assert dev()[:homelab][HomelabWeb.Endpoint][:http][:ip] == {127, 0, 0, 1}

      System.put_env("HOMELAB_DEV_LISTEN_ALL", "true")

      assert dev()[:homelab][HomelabWeb.Endpoint][:http][:ip] == {0, 0, 0, 0}
    end

    test "HOMELAB_DEV_LISTEN_ALL changes nothing in prod" do
      System.put_env("HOMELAB_DEV_LISTEN_ALL", "true")
      System.put_env("DATABASE_URL", @app_url)
      System.put_env("OBAN_DATABASE_URL", @oban_url)

      assert runtime(:prod)[:homelab][HomelabWeb.Endpoint][:http][:ip] ==
               {0, 0, 0, 0, 0, 0, 0, 0}
    end
  end

  defp dev do
    compile_time = Config.Reader.read!(Path.join(@config_dir, "config.exs"), env: :dev)
    dev = Config.Reader.read!(Path.join(@config_dir, "dev.exs"), env: :dev)
    Config.Reader.merge(Config.Reader.merge(compile_time, dev), runtime(:dev))
  end

  defp runtime(env), do: Config.Reader.read!(Path.join(@config_dir, "runtime.exs"), env: env)
end
