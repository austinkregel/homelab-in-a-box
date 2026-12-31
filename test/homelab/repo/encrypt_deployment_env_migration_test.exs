defmodule Homelab.Repo.EncryptDeploymentEnvMigrationTest do
  @moduledoc """
  The migration that encrypts what deployments stored of their environments. It cannot be
  undone and it runs on real passwords, so it is run here the way a boot runs it, over rows
  shaped like those of real installs.

  Each deployment is given the environment its container had, written out, and has to have
  exactly that one after.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Homelab.Crypto
  alias Homelab.Deployments
  alias Homelab.Deployments.{Environment, SpecBuilder}
  alias Homelab.MigrationRunner
  alias Homelab.Repo
  alias Homelab.ScratchDatabase
  alias Homelab.TestSecretKey

  @version 20_261_231_031_956

  # In every readable value, to look for afterwards.
  @marker "pl41n"

  @pem "-----BEGIN KEY-----\r\n#{@marker}\nline two\n\n  indented\t\n-----END KEY-----\n"

  setup do
    ScratchDatabase.start!(Repo)
    ScratchDatabase.start!(Homelab.ObanRepo)
    on_exit(fn -> Homelab.Settings.reset_cache() end)

    Ecto.Migrator.run(Repo, Ecto.Migrator.migrations_path(Repo), :up,
      to_exclusive: @version,
      log: false
    )

    {:ok, tenant: insert!("tenants", %{name: "Friends", slug: "friends"})}
  end

  # The schemas are the ones of the version after, so the rows are written without them.
  defp insert!(table, row) do
    now = NaiveDateTime.utc_now(:second)
    row = Map.merge(%{inserted_at: now, updated_at: now}, row)
    {1, [%{id: id}]} = Repo.insert_all(table, [row], returning: [:id])
    id
  end

  defp template!(slug, row) do
    insert!(
      "app_templates",
      Map.merge(
        %{
          slug: slug,
          name: slug,
          version: "1",
          image: "example/#{slug}:1",
          source: "seeded",
          auth_integration: false
        },
        row
      )
    )
  end

  defp deployment!(tenant, template, overrides, row \\ %{}) do
    insert!(
      "deployments",
      Map.merge(
        %{
          tenant_id: tenant,
          app_template_id: template,
          status: "running",
          env_overrides: overrides
        },
        row
      )
    )
  end

  defp secret!(deployment, key, value, encrypted \\ &Crypto.encrypt/1) do
    insert!("deployment_secrets", %{
      deployment_id: deployment,
      key: key,
      value: encrypted.(value)
    })
  end

  defp boot, do: MigrationRunner.start_link([])

  defp container_env(id) do
    {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(id))
    spec.env
  end

  defp rows(id) do
    id |> Deployments.get_deployment!() |> Environment.rows() |> Map.new(&{&1.key, &1})
  end

  # Every row of every table, as text.
  defp dump do
    %{rows: tables} =
      Repo.query!(
        "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public'"
      )

    for [table] <- tables, into: %{} do
      %{rows: rows} = Repo.query!(~s(SELECT to_jsonb(t\)::text FROM "#{table}" t ORDER BY 1))
      {table, rows}
    end
  end

  test "every container's environment is the same, byte for byte", %{tenant: tenant} do
    ciphertext = Crypto.encrypt("#{@marker}-inner")

    catalog =
      template!("catalog", %{
        default_env: %{"TZ" => "UTC", "MODE" => "default", "FROM_CATALOG" => "kept"}
      })

    plain =
      deployment!(tenant, catalog, %{
        "MODE" => "#{@marker}-override",
        "EMPTY" => "",
        "SPACES" => "  #{@marker} ",
        "PEM" => @pem,
        "UNICODE" => "#{@marker} pässwörd 🔑",
        "LOOKS_ENCRYPTED" => ciphertext,
        "NUMBER" => 8080,
        "FLAG" => true,
        "NOTHING" => nil,
        "lower_case" => "#{@marker}-lower"
      })

    # What HIAB generated took precedence over what was typed, and an empty value over a
    # default.
    generated = deployment!(tenant, catalog, %{"DB_PASSWORD" => "#{@marker}-shadowed"})
    secret!(generated, "DB_PASSWORD", "generated")
    secret!(generated, "MODE", "")
    secret!(generated, "ENCRYPTED_TWICE", ciphertext)

    without = deployment!(tenant, catalog, nil)

    compose =
      template!("stack-db", %{
        source: "compose",
        default_env: %{
          "POSTGRES_PASSWORD" => "#{@marker}-shared",
          "POSTGRES_DB" => "app",
          "CERT" => @pem
        },
        required_env: ["ROOT_PASSWORD"]
      })

    first = deployment!(tenant, compose, %{"ROOT_PASSWORD" => "#{@marker}-root"})

    second =
      deployment!(tenant, compose, %{
        "ROOT_PASSWORD" => "",
        "POSTGRES_PASSWORD" => "#{@marker}-own",
        "POSTGRES_DB" => ""
      })

    third = deployment!(tenant, compose, %{"ROOT_PASSWORD" => "#{@marker}-3"})
    secret!(third, "POSTGRES_PASSWORD", "generated-3")

    expected = %{
      plain => %{
        "TZ" => "UTC",
        "MODE" => "#{@marker}-override",
        "FROM_CATALOG" => "kept",
        "EMPTY" => "",
        "SPACES" => "  #{@marker} ",
        "PEM" => @pem,
        "UNICODE" => "#{@marker} pässwörd 🔑",
        "LOOKS_ENCRYPTED" => ciphertext,
        "NUMBER" => "8080",
        "FLAG" => "true",
        "NOTHING" => "",
        "lower_case" => "#{@marker}-lower"
      },
      generated => %{
        "TZ" => "UTC",
        "MODE" => "",
        "FROM_CATALOG" => "kept",
        "DB_PASSWORD" => "generated",
        "ENCRYPTED_TWICE" => ciphertext
      },
      without => %{"TZ" => "UTC", "MODE" => "default", "FROM_CATALOG" => "kept"},
      first => %{
        "POSTGRES_PASSWORD" => "#{@marker}-shared",
        "POSTGRES_DB" => "app",
        "CERT" => @pem,
        "ROOT_PASSWORD" => "#{@marker}-root"
      },
      second => %{
        "POSTGRES_PASSWORD" => "#{@marker}-own",
        "POSTGRES_DB" => "",
        "CERT" => @pem,
        "ROOT_PASSWORD" => ""
      },
      third => %{
        "POSTGRES_PASSWORD" => "generated-3",
        "POSTGRES_DB" => "app",
        "CERT" => @pem,
        "ROOT_PASSWORD" => "#{@marker}-3"
      }
    }

    assert boot() == :ignore

    for {id, env} <- expected, do: assert(container_env(id) == env)

    # Who set each value, and which are masked.
    assert %{
             "MODE" => %{from: :operator, secret: false},
             "TZ" => %{from: :catalog}
           } = rows(plain)

    assert %{"DB_PASSWORD" => %{from: :platform, secret: true}} = rows(generated)

    assert %{
             "POSTGRES_PASSWORD" => %{from: :compose, secret: true},
             "POSTGRES_DB" => %{from: :compose, secret: false},
             "ROOT_PASSWORD" => %{from: :operator, secret: true}
           } = rows(first)

    # Nothing readable is left, in any table.
    for {table, rows} <- dump(), do: refute(inspect(rows, limit: :infinity) =~ @marker, table)
  end

  test "what HIAB works out for a container still wins over the compose file, not over the operator",
       %{tenant: tenant} do
    stack =
      template!("signs-in", %{
        source: "compose",
        auth_integration: true,
        default_env: %{"OIDC_CLIENT_ID" => "from-compose", "OIDC_ISSUER" => "from-compose"}
      })

    id = deployment!(tenant, stack, %{"OIDC_ISSUER" => "typed"})
    assert boot() == :ignore

    assert %{"OIDC_CLIENT_ID" => "homelab_friends_signs-in", "OIDC_ISSUER" => "typed"} =
             container_env(id)
  end

  test "a template's own flag decides what is secret", %{tenant: tenant} do
    template =
      template!("declares", %{
        env_schema: %{
          "GREETING" => %{"secret" => true},
          "PUBLIC_TOKEN" => %{"secret" => false}
        }
      })

    id = deployment!(tenant, template, %{"GREETING" => "a", "PUBLIC_TOKEN" => "b"})
    assert boot() == :ignore
    assert %{"GREETING" => %{secret: true}, "PUBLIC_TOKEN" => %{secret: false}} = rows(id)
  end

  test "a compose template keeps its variables' names, and one nobody uses loses its values", %{
    tenant: tenant
  } do
    used =
      template!("used", %{
        source: "compose",
        default_env: %{"A" => "#{@marker}-a"},
        required_env: ["B"]
      })

    unused =
      template!("unused", %{source: "compose", default_env: %{"PASSWORD" => "#{@marker}-u"}})

    catalog = template!("catalog", %{default_env: %{"TZ" => "UTC"}})
    deployment!(tenant, used, %{"B" => "b"})

    assert boot() == :ignore

    read = fn id ->
      %{rows: [row]} =
        Repo.query!("SELECT default_env, required_env FROM app_templates WHERE id = $1", [id])

      row
    end

    assert read.(used) == [%{}, ["B", "A"]]
    assert read.(unused) == [%{}, ["PASSWORD"]]
    assert read.(catalog) == [%{"TZ" => "UTC"}, []]
  end

  test "what release steps recorded of an environment is removed", %{tenant: tenant} do
    template = template!("app", %{})
    deployment = deployment!(tenant, template, %{})

    release =
      insert!("releases", %{
        tenant_id: tenant,
        app_template_id: template,
        deployment_id: deployment,
        status: "running"
      })

    step =
      insert!("release_steps", %{
        release_id: release,
        type: "ensure_datastore_grants",
        status: "completed",
        position: 1,
        resource_handle: %{"user" => "#{@marker}-user", "database" => "app", "engine" => "mysql"}
      })

    assert boot() == :ignore

    assert %{rows: [[%{"engine" => "mysql"} = handle]]} =
             Repo.query!("SELECT resource_handle FROM release_steps WHERE id = $1", [step])

    assert Map.keys(handle) == ["engine"]
  end

  describe "what cannot be moved" do
    setup %{tenant: tenant} do
      template = template!("app", %{})
      {:ok, id: deployment!(tenant, template, %{"PASSWORD" => "#{@marker}-typed"})}
    end

    defp refused(fun) do
      before = dump()
      error = assert_raise RuntimeError, fun
      assert dump() == before
      refute error.message =~ @marker
      error.message
    end

    # The boot's key check finds this one first. The migration is run on its own here, as
    # `ecto.migrate` runs it.
    test "a value of another key stops it with nothing changed", %{id: id} do
      secret!(id, "READABLE", "fine")

      secret!(id, "IT'S_LOST", "x", fn value ->
        TestSecretKey.with_key("another-key", fn -> Crypto.encrypt(value) end)
      end)

      message =
        refused(fn ->
          Ecto.Migrator.run(Repo, Ecto.Migrator.migrations_path(Repo), :up, all: true, log: false)
        end)

      assert message =~ "Nothing was changed"
      assert message =~ "IT'S_LOST of app (deployment #{id})"
      assert message =~ "Homelab.Crypto.Rekey.run"

      # The statement it gives for a value that is lost is one that lets the upgrade go on.
      [statement] = Regex.run(~r/DELETE FROM deployment_secrets .*;/, message)
      Repo.query!(statement)
      assert boot() == :ignore
      assert container_env(id) == %{"PASSWORD" => "#{@marker}-typed", "READABLE" => "fine"}
    end

    test "a value that no environment can hold stops it with nothing changed", %{tenant: tenant} do
      template = template!("nested", %{})
      id = deployment!(tenant, template, %{"CONFIG" => %{"a" => "#{@marker}-nested"}})

      assert refused(&boot/0) =~ "CONFIG of nested (deployment #{id}) is not a text"
    end

    test "a wrong or blank key stops the boot before anything is encrypted with it", %{id: id} do
      secret!(id, "DB_PASSWORD", "generated")

      for key <- ["not-the-key", ""] do
        TestSecretKey.with_key(key, fn ->
          assert refused(&boot/0) =~ "secret_key_base"
        end)
      end

      assert boot() == :ignore

      assert container_env(id) == %{
               "PASSWORD" => "#{@marker}-typed",
               "DB_PASSWORD" => "generated"
             }
    end
  end

  test "the log has names and no values", %{tenant: tenant} do
    template = template!("app", %{})
    deployment!(tenant, template, %{"PASSWORD" => "#{@marker}-typed"})
    template!("unused", %{source: "compose", default_env: %{"OTHER" => "#{@marker}-u"}})

    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)
    log = capture_log(fn -> assert boot() == :ignore end)

    assert log =~ "PASSWORD"
    assert log =~ "OTHER"
    refute log =~ @marker
  end

  test "it cannot be rolled back", %{tenant: _tenant} do
    assert boot() == :ignore

    assert_raise Ecto.MigrationError, ~r/cannot be undone/, fn ->
      Ecto.Migrator.run(Repo, Ecto.Migrator.migrations_path(Repo), :down,
        to: @version,
        log: false
      )
    end
  end
end
