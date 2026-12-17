defmodule Homelab.Catalog.Enrichers.ComposeCommandTest do
  @moduledoc """
  What an imported compose service says about its entrypoint and command.

  The Compose spec (container_spec.md, `command` and `entrypoint`): `null` uses the
  image's own value, while `[]` and `''` override it to be empty. The parsed value keeps
  those apart the way the rest of the app does: nil inherits, `[]` clears.

  A string is split into words, not handed to a shell: compose-go decodes it with
  `shellwords.Parse` (types/command.go, github.com/mattn/go-shellwords v1.0.12), and the
  spec says the shell form "does not implicitly run in the context of the SHELL".
  """

  use ExUnit.Case, async: true

  alias Homelab.Catalog.Enrichers.ComposeParser

  defp parse_service(body) do
    ComposeParser.parse("""
    services:
      app:
        image: app:latest
    #{body}
    """)
  end

  defp service!(body) do
    {:ok, metadata} = parse_service(body)
    metadata
  end

  describe "emptied values" do
    test "an empty-string entrypoint clears the image's entrypoint" do
      assert service!(~s(    entrypoint: "")).entrypoint == []
    end

    test "an empty-list entrypoint clears the image's entrypoint" do
      assert service!("    entrypoint: []").entrypoint == []
    end

    test "an empty-string command clears the image's command" do
      assert service!(~s(    command: "")).command == []
    end

    test "an empty-list command clears the image's command" do
      assert service!("    command: []").command == []
    end

    test "a null or absent entrypoint and command inherit the image's" do
      assert %{entrypoint: nil, command: nil} = service!("    entrypoint: null")
      assert %{entrypoint: nil, command: nil} = service!("    command: ~")
      assert %{entrypoint: nil, command: nil} = service!("    restart: always")
    end

    test "parse_all keeps an emptied entrypoint per service" do
      {:ok, [service]} =
        ComposeParser.parse_all("""
        services:
          app:
            image: app:latest
            entrypoint: ""
            command: ["serve"]
        """)

      assert service.entrypoint == []
      assert service.command == ["serve"]
    end
  end

  describe "the string form" do
    test "is split into words, with no shell added" do
      assert service!("    command: bundle exec thin -p 3000").command ==
               ["bundle", "exec", "thin", "-p", "3000"]

      assert service!("    entrypoint: /code/entrypoint.sh -p 3000").entrypoint ==
               ["/code/entrypoint.sh", "-p", "3000"]
    end

    test "keeps quoted words together and drops the quotes" do
      assert service!(~s(    command: 'rails s -b "0.0.0.0" --pid ''/tmp/my app.pid''')).command ==
               ["rails", "s", "-b", "0.0.0.0", "--pid", "/tmp/my app.pid"]
    end

    test "keeps an explicit shell's script as one word" do
      assert service!(~s(    command: sh -c "chown -R 1000:1000 /data && exec app")).command ==
               ["sh", "-c", "chown -R 1000:1000 /data && exec app"]
    end

    test "keeps an empty quoted word" do
      assert service!(~s(    command: 'app --name ""')).command == ["app", "--name", ""]
    end

    test "a backslash escapes the next character outside single quotes" do
      assert service!(~S(    command: 'echo a\ b "c\"d" ''e\f''')).command ==
               ["echo", "a b", ~S(c"d), ~S(e\f)]
    end

    test "joins adjacent quoted and bare parts into one word" do
      assert service!(~s(    command: 'say --msg="hello world"x')).command ==
               ["say", "--msg=hello worldx"]
    end

    test "an unterminated quote is refused" do
      assert {:error, {:invalid_command, "command", ~s(echo "hi), reason}} =
               parse_service(~s(    command: 'echo "hi'))

      assert reason =~ "quote"
    end

    test "shell syntax outside quotes is refused instead of cut off" do
      # Compose stops reading the string at the first unquoted `;`, `&`, `|`, `<` or
      # `>` and runs only what came before it.
      for command <- ["migrate && serve", "a; b", "a | b", "a > log", "echo $(date)"] do
        assert {:error, {:invalid_command, "command", ^command, reason}} =
                 parse_service("    command: '#{command}'")

        assert reason =~ "shell"
      end
    end

    test "a refused entrypoint fails parse_all too" do
      assert {:error, {:invalid_command, "entrypoint", "run || true", _reason}} =
               ComposeParser.parse_all("""
               services:
                 app:
                   image: app:latest
                   entrypoint: run || true
               """)
    end
  end
end
