defmodule Homelab.SeedFromEnvTest do
  @moduledoc """
  The first-boot seed (`HOMELAB_SEED_SETUP=true`): every write it makes either lands or
  stops the boot naming what was refused, and a value the operator did not set is never
  written over one they saved in the setup wizard.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Homelab.Config
  alias Homelab.Deployments.NetworkRange
  alias Homelab.MigrationRunner
  alias Homelab.Settings
  alias Homelab.SignInProvider

  setup :verify_on_exit!

  @compose Path.expand("../../docker-compose.prod.yml", __DIR__)

  @seeded [
    {"HOMELAB_INSTANCE_NAME", "instance_name", "Lab North"},
    {"HOMELAB_BASE_DOMAIN", "base_domain", "lab.example.com"},
    {"HOMELAB_OIDC_ISSUER", "oidc_issuer", "https://id.example.com"},
    {"HOMELAB_OIDC_CLIENT_ID", "oidc_client_id", "hiab"},
    {"HOMELAB_OIDC_CLIENT_SECRET", "oidc_client_secret", "s3cret"},
    {"HOMELAB_ORCHESTRATOR", "orchestrator", "docker_engine"},
    {"HOMELAB_GATEWAY", "gateway", "traefik"}
  ]

  setup do
    original = Application.get_env(:homelab, :orchestrator)
    # Nothing pins one, as in production (config/config.exs).
    Application.put_env(:homelab, :orchestrator, nil)
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Settings.reset_cache()
    Config.reset_inferred_orchestrator()

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive", "ControlAvailable" => false}}}

      "/containers/json?" <> _query, _opts ->
        {:ok, []}
    end)

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, original)
      Config.reset_inferred_orchestrator()
      Settings.reset_cache()
    end)

    put_env_for_test("HOMELAB_SEED_SETUP", "true")
    for {env, _key, _value} <- @seeded, do: put_env_for_test(env, nil)
    put_env_for_test("HOMELAB_NETWORK_RANGE", nil)

    :ok
  end

  describe "a write the database refuses" do
    for {env, key, value} <- @seeded do
      test "stops the boot, naming #{key} and why" do
        put_env_for_test(unquote(env), unquote(value))
        reject_as_duplicate("system_settings", "key", unquote(key), "system_settings_key_index")

        error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

        assert error.message =~ "Could not seed #{unquote(key)} from #{unquote(env)}"
        assert error.message =~ "has already been taken"
        assert Settings.get(unquote(key)) == nil
      end
    end

    test "stops the boot when setup cannot be marked complete" do
      put_env_for_test("HOMELAB_OIDC_ISSUER", "https://id.example.com")
      put_env_for_test("HOMELAB_OIDC_CLIENT_ID", "hiab")
      put_env_for_test("HOMELAB_OIDC_CLIENT_SECRET", "s3cret")

      reject_as_duplicate(
        "system_settings",
        "key",
        "setup_completed",
        "system_settings_key_index"
      )

      error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

      assert error.message =~ "Could not mark setup complete"
      assert error.message =~ "has already been taken"
      refute Settings.setup_completed?()
    end

    test "stops the boot when the default space cannot be created" do
      reject_as_duplicate("tenants", "slug", "development", "tenants_slug_index")

      error = assert_raise RuntimeError, fn -> MigrationRunner.start_link([]) end

      assert error.message =~ ~s(Could not create the default "development" space)
      assert error.message =~ "has already been taken"
      assert {:error, _} = Homelab.Tenants.get_tenant_by_slug("development")
    end
  end

  test "an issuer and a client without its secret leave setup unfinished, and the log says why" do
    put_env_for_test("HOMELAB_OIDC_ISSUER", "https://id.example.com")
    put_env_for_test("HOMELAB_OIDC_CLIENT_ID", "hiab")

    log = capture_log(fn -> assert MigrationRunner.start_link([]) == :ignore end)

    refute Settings.setup_completed?()
    assert log =~ "HOMELAB_OIDC_CLIENT_SECRET"
  end

  # Setup is unfinished (no OIDC issuer yet), so the seed runs on every boot. The
  # operator named the instance in the wizard's first step, then restarted.
  describe "a boot of docker-compose.prod.yml before setup is finished" do
    test "keeps the instance name the wizard saved when .env sets none" do
      {:ok, _} = Settings.set("instance_name", "Lab North")
      boot_env_from_compose!(operator_env())

      assert MigrationRunner.start_link([]) == :ignore
      refute Settings.setup_completed?()
      assert Settings.get("instance_name") == "Lab North"
    end

    test "records no instance name when neither .env nor the wizard sets one" do
      boot_env_from_compose!(operator_env())

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("instance_name") == nil
    end

    test "records the instance name .env sets, as the operator's choice" do
      {:ok, _} = Settings.set("instance_name", "Lab North")
      boot_env_from_compose!([{"HOMELAB_INSTANCE_NAME", "Lab South"} | operator_env()])

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("instance_name") == "Lab South"
    end

    test "has the network range .env sets looked at, in place of the one that was saved" do
      {:ok, _} = Settings.set("network_range", "10.60.0.0/16")
      boot_env_from_compose!(operator_env())
      assert MigrationRunner.start_link([]) == :ignore
      assert NetworkRange.get() == "10.60.0.0/16"

      boot_env_from_compose!([{"HOMELAB_NETWORK_RANGE", "10.70.0.0/16"} | operator_env()])
      assert MigrationRunner.start_link([]) == :ignore
      assert {NetworkRange.pending?(), NetworkRange.get()} == {true, "10.70.0.0/16"}

      # Checked and saved, it stays.
      {:ok, _} = Settings.set("network_range", "10.70.0.0/16")
      assert MigrationRunner.start_link([]) == :ignore
      refute NetworkRange.pending?()
    end

    test "keeps the network range that is saved when .env has only blanks for it" do
      {:ok, _} = Settings.set("network_range", "10.60.0.0/16")
      boot_env_from_compose!(operator_env())
      put_env_for_test("HOMELAB_NETWORK_RANGE", "  ")

      assert MigrationRunner.start_link([]) == :ignore
      assert {NetworkRange.pending?(), NetworkRange.get()} == {false, "10.60.0.0/16"}
    end

    test "keeps the network range that is saved once setup is finished" do
      {:ok, _} = Settings.set("network_range", "10.60.0.0/16")
      {:ok, _} = Settings.mark_setup_completed()
      boot_env_from_compose!([{"HOMELAB_NETWORK_RANGE", "10.70.0.0/16"} | operator_env()])

      assert MigrationRunner.start_link([]) == :ignore
      assert {NetworkRange.pending?(), NetworkRange.get()} == {false, "10.60.0.0/16"}
    end

    # An upgrade: setup is finished, and no range was ever saved.
    test "has the network range .env sets looked at after setup too, while none is saved" do
      {:ok, _} = Settings.mark_setup_completed()
      boot_env_from_compose!([{"HOMELAB_NETWORK_RANGE", "10.70.0.0/16"} | operator_env()])

      assert MigrationRunner.start_link([]) == :ignore
      assert {NetworkRange.pending?(), NetworkRange.get()} == {true, "10.70.0.0/16"}
    end

    test "keeps the client HIAB made at its provider, whatever .env says" do
      :ok = SignInProvider.use_provider(provider())
      sign_in_with("https://auth.lab.example.com", "homelab-hiab", "made-by-hiab")
      boot_env_from_compose!(operator_env() ++ own_provider_env())

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("oidc_issuer") == "https://auth.lab.example.com"
      assert Settings.get("oidc_client_id") == "homelab-hiab"
      assert Settings.get("oidc_client_secret") == "made-by-hiab"
      assert Settings.get("base_domain") == "lab.example.com"
    end

    test "still takes the client from .env while nobody has signed in at the provider" do
      :ok = SignInProvider.use_provider(provider())
      boot_env_from_compose!(operator_env() ++ own_provider_env())

      assert MigrationRunner.start_link([]) == :ignore
      assert Settings.get("oidc_issuer") == "https://id.example.com"
      assert Settings.get("oidc_client_secret") == "s3cret"
    end
  end

  defp provider do
    %{
      "kind" => "authentik",
      "client" => %{
        "issuer" => "https://auth.lab.example.com",
        "client_id" => "homelab-hiab",
        "client_secret" => "made-by-hiab"
      }
    }
  end

  # What an operator who followed the install guide has in `.env`: no OIDC client, so setup
  # stays incomplete and the wizard runs.
  defp operator_env,
    do: [{"HOMELAB_BASE_DOMAIN", "lab.example.com"}, {"PHX_HOST", "lab.example.com"}]

  defp own_provider_env do
    [
      {"HOMELAB_OIDC_ISSUER", "https://id.example.com"},
      {"HOMELAB_OIDC_CLIENT_ID", "hiab"},
      {"HOMELAB_OIDC_CLIENT_SECRET", "s3cret"}
    ]
  end

  defp sign_in_with(issuer, id, secret) do
    {:ok, _} = Settings.set("oidc_issuer", issuer)
    {:ok, _} = Settings.set("oidc_client_id", id)
    {:ok, _} = Settings.set("oidc_client_secret", secret, encrypt: true)
  end

  # The `homelab` service's environment as `docker compose config` renders it from
  # `operator_env` and nothing else, put into this VM's environment for the boot to read.
  # Rendering does not talk to a daemon; DOCKER_HOST names a port nothing listens on so
  # that it could never reach the host's.
  defp boot_env_from_compose!(operator_env) do
    dir = Path.join(System.tmp_dir!(), "hiab-seed-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    File.cp!(@compose, Path.join(dir, "docker-compose.prod.yml"))
    # `env_file: .env` must exist; the operator's values are passed below instead.
    File.write!(Path.join(dir, ".env"), "")

    clean =
      System.get_env()
      |> Map.keys()
      |> Enum.filter(&(String.starts_with?(&1, "HOMELAB_") or String.starts_with?(&1, "PHX_")))
      |> Enum.map(&{&1, nil})

    daemon = [{"DOCKER_HOST", "tcp://127.0.0.1:1"}, {"DOCKER_CONTEXT", nil}]

    {out, 0} =
      System.cmd(
        "docker",
        ["compose", "-f", "docker-compose.prod.yml", "config", "--format", "json"],
        cd: dir,
        env: clean ++ daemon ++ operator_env,
        stderr_to_stdout: false
      )

    env = Jason.decode!(out)["services"]["homelab"]["environment"]

    for {key, value} <- env,
        String.starts_with?(key, "HOMELAB_"),
        do: put_env_for_test(key, value || "")

    env
  end

  defp put_env_for_test(key, value) do
    previous = System.get_env(key)
    restore_env(key, value)
    on_exit(fn -> restore_env(key, previous) end)
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)

  # As a concurrent insert of the same row would: Postgres reports the unique index, and
  # Ecto hands the write back as an invalid changeset rather than raising.
  defp reject_as_duplicate(table, column, value, constraint) do
    Repo.query!("""
    CREATE FUNCTION reject_as_duplicate() RETURNS trigger AS $$
    BEGIN
      IF NEW.#{column} = '#{value}' THEN
        RAISE EXCEPTION USING ERRCODE = 'unique_violation',
          CONSTRAINT = '#{constraint}',
          MESSAGE = 'duplicate key value violates unique constraint "#{constraint}"';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER reject_as_duplicate BEFORE INSERT OR UPDATE ON #{table}
    FOR EACH ROW EXECUTE FUNCTION reject_as_duplicate()
    """)
  end
end
