defmodule Homelab.BootstrapTest do
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Homelab.Bootstrap

  setup :verify_on_exit!

  # Route this process's Docker client to the mock (no global state mutated).
  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  describe "ensure_infrastructure/0" do
    test "is a no-op when the app does not provision its database" do
      Application.put_env(:homelab, :provision_database, false)
      on_exit(fn -> Application.delete_env(:homelab, :provision_database) end)

      assert :ok = Bootstrap.ensure_infrastructure()
    end

    test "does not touch the Docker client when the app does not provision its database (mocked daemon)" do
      Application.put_env(:homelab, :provision_database, false)
      on_exit(fn -> Application.delete_env(:homelab, :provision_database) end)

      # No `expect`/`stub` on the mock: verify_on_exit! confirms the gate
      # short-circuits before any Docker provisioning request is issued.
      assert :ok = Bootstrap.ensure_infrastructure()
    end
  end

  describe "ensure_infrastructure/0 provisioning (mocked daemon)" do
    setup do
      original_repo = Application.get_env(:homelab, Homelab.Repo)
      original_oban = Application.get_env(:homelab, Homelab.ObanRepo)
      original_hostname = System.get_env("HOSTNAME")
      # Ensure own-container detection returns nil so no network-join call is made.
      System.delete_env("HOSTNAME")

      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listen)

      # The generated Postgres password must land somewhere durable or bootstrap refuses
      # to continue, so give it a real directory rather than the unwritable /run/secrets.
      secrets_dir =
        Path.join(System.tmp_dir!(), "hiab-bootstrap-#{System.unique_integer([:positive])}")

      original_secrets_dir = System.get_env("HOMELAB_SECRETS_DIR")
      System.put_env("HOMELAB_SECRETS_DIR", secrets_dir)

      Application.put_env(:homelab, :provision_database, true)
      Application.put_env(:homelab, :bootstrap_wait, attempts: 30, interval_ms: 0)
      Application.put_env(:homelab, :bootstrap_tcp_target, {~c"localhost", port})

      on_exit(fn ->
        Application.put_env(:homelab, Homelab.Repo, original_repo)
        Application.put_env(:homelab, Homelab.ObanRepo, original_oban)
        if original_hostname, do: System.put_env("HOSTNAME", original_hostname)
        Application.delete_env(:homelab, :provision_database)
        Application.delete_env(:homelab, :bootstrap_wait)
        Application.delete_env(:homelab, :bootstrap_tcp_target)

        if original_secrets_dir,
          do: System.put_env("HOMELAB_SECRETS_DIR", original_secrets_dir),
          else: System.delete_env("HOMELAB_SECRETS_DIR")

        File.rm_rf(secrets_dir)
        :gen_tcp.close(listen)
      end)

      %{secrets_dir: secrets_dir}
    end

    test "persists the generated Postgres password", %{secrets_dir: secrets_dir} do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/networks/homelab-iab-internal", _ ->
          {:ok, %{"Containers" => %{}}}

        "/volumes/" <> _, _ ->
          {:ok, %{}}

        "/containers/" <> _, _ ->
          {:ok, %{"State" => %{"Running" => true, "Health" => %{"Status" => "healthy"}}}}
      end)

      capture_log(fn -> assert :ok = Bootstrap.ensure_infrastructure() end)

      password = File.read!(Path.join(secrets_dir, "pg_password"))
      assert String.length(password) >= 32

      # A second run reuses it rather than generating a password the running Postgres
      # container would no longer accept.
      capture_log(fn -> assert :ok = Bootstrap.ensure_infrastructure() end)
      assert File.read!(Path.join(secrets_dir, "pg_password")) == password
    end

    # An unpersisted password is one the next restart cannot reproduce, which leaves the
    # database it protects unreachable and every deployment record with it.
    test "refuses to continue when the password cannot be persisted" do
      blocker = Path.join(System.tmp_dir!(), "hiab-blocked-#{System.unique_integer([:positive])}")
      File.write!(blocker, "")
      System.put_env("HOMELAB_SECRETS_DIR", Path.join(blocker, "nested"))
      on_exit(fn -> File.rm_rf(blocker) end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/networks/homelab-iab-internal", _ -> {:ok, %{"Containers" => %{}}}
        "/volumes/" <> _, _ -> {:ok, %{}}
        "/containers/" <> _, _ -> {:ok, %{"State" => %{"Running" => true}}}
      end)

      assert_raise RuntimeError, ~r/Could not persist the Postgres password/, fn ->
        capture_log(fn -> Bootstrap.ensure_infrastructure() end)
      end
    end

    test "when everything already exists, returns :ok and configures the repo hostname" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/networks/homelab-iab-internal", _ ->
          {:ok, %{"Containers" => %{}}}

        "/volumes/" <> _, _ ->
          {:ok, %{}}

        "/containers/" <> _, _ ->
          {:ok, %{"State" => %{"Running" => true, "Health" => %{"Status" => "healthy"}}}}
      end)

      log = capture_log(fn -> assert :ok = Bootstrap.ensure_infrastructure() end)

      # HOSTNAME is unset by the setup, so the self-join is skipped rather than
      # attempted against a container id that does not exist.
      assert log =~ "could not determine own container ID"

      assert Application.get_env(:homelab, Homelab.Repo)[:hostname] == "homelab-iab-postgres"
    end

    test "creates network, volumes, and the Postgres container when missing" do
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _ -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
        "/networks/homelab-iab-internal", _ -> {:error, {:not_found, ""}}
        "/volumes/" <> _, _ -> {:error, {:not_found, ""}}
        "/containers/" <> _, _ -> {:error, {:not_found, ""}}
      end)

      stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
        send(test_pid, {:post, path, body})

        cond do
          String.contains?(path, "/containers/") and String.contains?(path, "/create") ->
            {:ok, %{"Id" => "new_container"}}

          true ->
            {:ok, %{}}
        end
      end)

      stub(Homelab.Mocks.DockerClient, :post_stream, fn path, _opts ->
        send(test_pid, {:post_stream, path})
        :ok
      end)

      # Container GET keeps returning not_found, so wait_for_postgres times out;
      # we only care that the create requests were shaped correctly.
      log =
        capture_log(fn ->
          assert {:error, :postgres_timeout} = Bootstrap.ensure_infrastructure()
        end)

      assert log =~ "Bootstrap failed: :postgres_timeout"

      assert_received {:post, "/networks/create", %{"Name" => "homelab-iab-internal"}}
      assert_received {:post, "/volumes/create", %{"Name" => "homelab-iab-postgres-data"}}

      assert_received {:post_stream,
                       "/images/create?fromImage=timescale/timescaledb&tag=2.17.2-pg17"}

      assert_received {:post, "/containers/create?name=homelab-iab-postgres", create_body}
      assert "POSTGRES_DB=homelab_prod" in create_body["Env"]

      # Identifies the container as part of the plane, so its own Containers page
      # does not report it as an unmanaged stray.
      assert create_body["Labels"]["homelab.system"] == "true"
      assert create_body["Labels"]["homelab.system.role"] == "database"

      # And deliberately NOT managed: the reconciler severs and then removes any
      # managed container with no deployment row, and this one has none.
      refute Map.has_key?(create_body["Labels"], "homelab.managed")
    end

    test "maps a network check failure to {:network_check_failed, _}" do
      stub(Homelab.Mocks.DockerClient, :get, fn
        "/networks/homelab-iab-internal", _ -> {:error, :econnrefused}
      end)

      log =
        capture_log(fn ->
          assert {:error, {:network_check_failed, :econnrefused}} =
                   Bootstrap.ensure_infrastructure()
        end)

      assert log =~ "Bootstrap failed: {:network_check_failed, :econnrefused}"
    end

    test "times out when Postgres never reports healthy" do
      Application.put_env(:homelab, :bootstrap_wait, attempts: 1, interval_ms: 0)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/networks/homelab-iab-internal", _ -> {:ok, %{"Containers" => %{}}}
        "/volumes/" <> _, _ -> {:ok, %{}}
        # Running but never healthy.
        "/containers/" <> _, _ -> {:ok, %{"State" => %{"Running" => true}}}
      end)

      log =
        capture_log(fn ->
          assert {:error, :postgres_timeout} = Bootstrap.ensure_infrastructure()
        end)

      assert log =~ "Bootstrap failed: :postgres_timeout"
    end
  end

  describe "maybe_seed_from_env/0" do
    test "does nothing when HOMELAB_SEED_SETUP is not set" do
      System.delete_env("HOMELAB_SEED_SETUP")
      assert Bootstrap.maybe_seed_from_env() in [:ok, nil]
    end

    test "seeds settings and marks setup complete when OIDC is provided" do
      Homelab.Settings.init_cache()
      System.put_env("HOMELAB_SEED_SETUP", "true")
      System.put_env("HOMELAB_INSTANCE_NAME", "TestLab")
      System.put_env("HOMELAB_BASE_DOMAIN", "test.local")
      System.put_env("HOMELAB_OIDC_ISSUER", "https://id.test.local")
      System.put_env("HOMELAB_OIDC_CLIENT_ID", "test-client")
      System.put_env("HOMELAB_OIDC_CLIENT_SECRET", "test-secret")

      on_exit(fn ->
        for k <- ~w(HOMELAB_SEED_SETUP HOMELAB_INSTANCE_NAME HOMELAB_BASE_DOMAIN
                    HOMELAB_OIDC_ISSUER HOMELAB_OIDC_CLIENT_ID HOMELAB_OIDC_CLIENT_SECRET),
            do: System.delete_env(k)
      end)

      Bootstrap.maybe_seed_from_env()

      assert Homelab.Settings.get("instance_name") == "TestLab"
      assert Homelab.Settings.get("base_domain") == "test.local"
      assert Homelab.Settings.setup_completed?()
    end

    test "seeds settings but leaves setup INCOMPLETE when OIDC is missing" do
      Homelab.Settings.init_cache()
      # The ETS cache leaks across tests (DB rolls back, cache doesn't), so a prior
      # test's seeded oidc_issuer/setup_completed would fool the guard. Clear them.
      Enum.each(~w(setup_completed oidc_issuer oidc_client_id), &Homelab.Settings.evict/1)
      System.put_env("HOMELAB_SEED_SETUP", "true")
      System.put_env("HOMELAB_INSTANCE_NAME", "TestLab")
      # No HOMELAB_OIDC_ISSUER / CLIENT_ID.

      on_exit(fn ->
        System.delete_env("HOMELAB_SEED_SETUP")
        System.delete_env("HOMELAB_INSTANCE_NAME")
      end)

      log = capture_log(fn -> Bootstrap.maybe_seed_from_env() end)
      assert log =~ "OIDC issuer, client ID or client secret not provided"

      # Settings still seed, but marking complete without OIDC would trap the UI in
      # the / -> /auth/oidc -> /setup -> / redirect loop, so it must stay incomplete.
      assert Homelab.Settings.get("instance_name") == "TestLab"
      refute Homelab.Settings.setup_completed?()
    end

    test "skips seeding when setup is already completed" do
      Homelab.Settings.init_cache()
      Homelab.Settings.mark_setup_completed()
      System.put_env("HOMELAB_SEED_SETUP", "true")
      System.put_env("HOMELAB_INSTANCE_NAME", "ShouldNotAppear")

      on_exit(fn ->
        System.delete_env("HOMELAB_SEED_SETUP")
        System.delete_env("HOMELAB_INSTANCE_NAME")
      end)

      Bootstrap.maybe_seed_from_env()

      refute Homelab.Settings.get("instance_name") == "ShouldNotAppear"
    end
  end
end
