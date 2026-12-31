defmodule HomelabWeb.SettingsSectionsTest do
  # Each Settings section is rendered by its own module under
  # `HomelabWeb.SettingsLive.*Section`, dispatched from `SettingsLive.render/1`. These
  # render every section through the LiveView, in the states its assigns produce, and
  # check its key elements — and that no other section's are on the page.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Backups.Keys
  alias Homelab.Settings

  setup :set_mox_global
  setup :verify_on_exit!

  # One element per section that only that section renders. Every section with editable
  # fields renders `#settings-form`, so those are found by a field only they have; Catalog
  # and Users by the events their controls send.
  @markers %{
    "general" => "#settings-form input[name='general[instance_name]']",
    "authentication" => "#settings-form input[name='oidc[issuer]']",
    "infrastructure" => "#settings-form input[name='storage[managed_root]']",
    "backups" => "#settings-form input[name='target[kind]']",
    "dns" => "#settings-form select[name='dns[registrar]']",
    "registry" => "#settings-form input[name='registry[username]']",
    "registries" => "#settings-form input[name='registry[ghcr_username]']",
    "catalog" => "button[phx-click='toggle_catalog']",
    "import" => "#import-roots",
    "users" => "form[phx-change='update_user_role']"
  }

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    prev_client = Application.get_env(:homelab, :docker_client)
    prev_secrets = System.get_env("HOMELAB_SECRETS_DIR")

    dir =
      Path.join(System.tmp_dir!(), "hiab-settings-sections-#{System.unique_integer([:positive])}")

    System.put_env("HOMELAB_SECRETS_DIR", dir)

    on_exit(fn ->
      if prev_client,
        do: Application.put_env(:homelab, :docker_client, prev_client),
        else: Application.delete_env(:homelab, :docker_client)

      if prev_secrets,
        do: System.put_env("HOMELAB_SECRETS_DIR", prev_secrets),
        else: System.delete_env("HOMELAB_SECRETS_DIR")

      File.rm_rf(dir)

      Enum.each(
        ~w(acme_dns_api_token backup_recovery_key_escrowed enabled_catalogs),
        &Settings.delete/1
      )
    end)

    :ok
  end

  defp open(conn, section) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=#{section}")

    # Backups looks at the destination in a task. One that a test's end kills in a query
    # takes the connection with it that `on_exit` deletes the settings on.
    if section == "backups", do: render_async(view, 2_000)
    view
  end

  defp assert_only_section(view, section) do
    assert has_element?(view, @markers[section]), "#{section} did not render"

    for {other, marker} <- @markers, other != section do
      refute has_element?(view, marker), "#{other} rendered alongside #{section}"
    end
  end

  describe "every section renders on its own" do
    for section <-
          ~w(general authentication infrastructure backups dns registry registries catalog import users) do
      test "#{section}", %{conn: conn} do
        assert_only_section(open(conn, unquote(section)), unquote(section))
      end
    end

    test "an unknown section shows General", %{conn: conn} do
      assert_only_section(open(conn, "nope"), "general")
    end

    test "the retired Danger Zone section shows General", %{conn: conn} do
      assert_only_section(open(conn, "danger_zone"), "general")
    end

    test "the sidebar switches from one section to another", %{conn: conn} do
      view = open(conn, "general")

      view |> element("a[phx-value-section='dns']") |> render_click()

      assert_only_section(view, "dns")
    end
  end

  describe "general" do
    test "renders the form with each field", %{conn: conn} do
      view = open(conn, "general")

      for field <- ~w(instance_name base_domain wildcard_domains) do
        assert has_element?(view, "#settings-form input[name='general[#{field}]']")
      end
    end
  end

  describe "authentication" do
    test "renders the OIDC and forward-auth fields in the one settings form", %{conn: conn} do
      view = open(conn, "authentication")

      assert has_element?(view, "#settings-form #oidc-settings input[name='oidc[issuer]']")
      assert has_element?(view, "#settings-form #oidc-settings input[name='oidc[client_secret]']")
      assert has_element?(view, "#settings-form #oidc-settings button[phx-click='test_oidc']")

      assert has_element?(
               view,
               "#settings-form #forward-auth-settings input[name='forward_auth[forward_auth_address]']"
             )
    end
  end

  describe "infrastructure" do
    setup do
      Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)
      :ok
    end

    defp swarm_spec do
      %{
        "Name" => "default",
        "Orchestration" => %{"TaskHistoryRetentionLimit" => 5},
        "Raft" => %{
          "ElectionTick" => 10,
          "HeartbeatTick" => 1,
          "SnapshotInterval" => 10_000,
          "LogEntriesForSlowFollowers" => 500
        },
        "Dispatcher" => %{"HeartbeatPeriod" => 5_000_000_000},
        "CAConfig" => %{"NodeCertExpiry" => 7_776_000_000_000_000},
        "EncryptionConfig" => %{"AutoLockManagers" => false},
        "TaskDefaults" => %{}
      }
    end

    test "with Swarm selected, renders the cluster levers from the loaded swarm values",
         %{conn: conn} do
      stub(Homelab.Mocks.Orchestrator, :driver_id, fn -> "docker_swarm" end)

      stub(Homelab.Mocks.DockerClient, :get, fn
        "/info", _ ->
          {:ok,
           %{
             "Swarm" => %{
               "LocalNodeState" => "active",
               "ControlAvailable" => true,
               "Nodes" => 3,
               "Managers" => 1
             }
           }}

        "/swarm", _ ->
          {:ok, %{"ID" => "swarm-abc", "Version" => %{"Index" => 42}, "Spec" => swarm_spec()}}

        "/version", _ ->
          {:ok, %{"Version" => "26.1.4"}}

        "/containers/json?all=true&filters=" <> _network, _ ->
          {:ok, []}

        "/services", _ ->
          {:ok, []}
      end)

      view = open(conn, "infrastructure")

      assert_only_section(view, "infrastructure")
      assert has_element?(view, "#settings-form #swarm-settings")
      assert has_element?(view, "input[name='swarm[task_history_retention_limit]'][value='5']")
      assert has_element?(view, "button[phx-click='save_orchestrator']")
      assert has_element?(view, "button[phx-click='save_gateway']")
    end

    test "with Docker Engine selected, renders the daemon panel and no cluster levers",
         %{conn: conn} do
      stub(Homelab.Mocks.Orchestrator, :driver_id, fn -> "docker_engine" end)

      stub(Homelab.Mocks.DockerClient, :get, fn _, _ ->
        {:error, {:connection_error, :econnrefused}}
      end)

      view = open(conn, "infrastructure")

      assert_only_section(view, "infrastructure")
      refute has_element?(view, "#swarm-settings")
      assert has_element?(view, "#settings-form input[name='storage[managed_root]']")
    end
  end

  describe "backups" do
    test "without a key, offers to generate one; the S3 kind shows its fields", %{conn: conn} do
      view = open(conn, "backups")

      assert has_element?(view, "#backup-target-status")
      assert has_element?(view, "#generate-recovery-key")
      refute has_element?(view, "#reveal-recovery-key")
      assert has_element?(view, "#settings-form input[name='target[root]']")
      refute has_element?(view, "#settings-form input[name='target[s3_bucket]']")

      view |> element("#backup-kind-s3") |> render_click()

      assert has_element?(view, "#settings-form input[name='target[s3_bucket]']")
      refute has_element?(view, "#settings-form input[name='target[root]']")
      assert has_element?(view, "#settings-save")
    end

    test "with a key, reveals, escrows and hides it", %{conn: conn} do
      Keys.ensure!()
      view = open(conn, "backups")

      assert has_element?(view, "#reveal-recovery-key")
      refute has_element?(view, "#generate-recovery-key")

      view |> element("#reveal-recovery-key") |> render_click()
      assert has_element?(view, "#recovery-key-value")
      assert has_element?(view, "#confirm-recovery-key-escrow")

      view |> element("#confirm-recovery-key-escrow") |> render_click()
      refute has_element?(view, "#recovery-key-value")

      view |> element("#reveal-recovery-key") |> render_click()
      refute has_element?(view, "#confirm-recovery-key-escrow")

      view |> element("#hide-recovery-key") |> render_click()
      refute has_element?(view, "#recovery-key-value")
    end
  end

  describe "dns" do
    test "renders every provider select and the record address", %{conn: conn} do
      view = open(conn, "dns")

      for select <- ~w(registrar public_dns_provider internal_dns_provider) do
        assert has_element?(view, "#settings-form select[name='dns[#{select}]']")
      end

      assert has_element?(view, "#dns-publish-address")
      refute has_element?(view, "#clear-acme-dns-api-token")
    end

    test "a stored ACME token can be cleared", %{conn: conn} do
      Settings.set("acme_dns_api_token", "token", encrypt: true)
      view = open(conn, "dns")

      view |> element("#clear-acme-dns-api-token") |> render_click()

      refute has_element?(view, "#clear-acme-dns-api-token")
      assert Settings.get("acme_dns_api_token") == nil
    end
  end

  describe "registry and registries" do
    test "the self-hosted registry offers to enable itself", %{conn: conn} do
      view = open(conn, "registry")

      assert has_element?(view, "#settings-form input[name='registry[username]']")
      assert has_element?(view, "button[phx-click='enable_registry']")
      refute has_element?(view, "button[phx-click='disable_registry']")
    end

    test "each pull registry has its own group in the one settings form", %{conn: conn} do
      view = open(conn, "registries")

      assert has_element?(
               view,
               "#settings-form #registry-ghcr input[name='registry[ghcr_token]']"
             )

      assert has_element?(
               view,
               "#settings-form #registry-ecr input[name='registry[ecr_access_key]']"
             )

      assert has_element?(
               view,
               "#settings-form #registry-dockerhub input[name='registry[docker_hub_token]']"
             )
    end
  end

  describe "catalog" do
    test "toggling a source re-renders it enabled", %{conn: conn} do
      view = open(conn, "catalog")

      refute has_element?(view, "button[phx-value-id='curated'][aria-checked='true']")

      view |> element("button[phx-value-id='curated']") |> render_click()

      assert has_element?(view, "button[phx-value-id='curated'][aria-checked='true']")
    end
  end

  describe "import" do
    test "shows both roots read-only, linked to Infrastructure, and the discover control",
         %{conn: conn} do
      view = open(conn, "import")

      assert has_element?(view, "#import-adoption-root")
      assert has_element?(view, "#import-roots-edit[href='/settings?section=infrastructure']")
      refute has_element?(view, "input[name='adoption[root]']")
      refute has_element?(view, "input[name='managed[root]']")
      refute has_element?(view, "input[name^='storage[']")
      refute has_element?(view, "#settings-form")
      assert has_element?(view, "button[phx-click='run_discovery']")
      refute has_element?(view, "#import-tenant-form")
    end
  end

  describe "users" do
    test "lists each user with a role select", %{conn: conn, user: user} do
      view = open(conn, "users")

      assert has_element?(view, "input[name='user_id'][value='#{user.id}']")
      assert has_element?(view, "select[name='role'] option[value='admin'][selected]")
    end
  end

  describe "what the Danger Zone held" do
    test "HTTPS enforcement is offered on General only while it is on", %{conn: conn} do
      view = open(conn, "general")
      refute has_element?(view, "#disable-tls-enforcement")

      Settings.set(Homelab.Infrastructure.tls_enforced_setting(), "true")
      on_exit(fn -> Settings.delete(Homelab.Infrastructure.tls_enforced_setting()) end)

      assert has_element?(open(conn, "general"), "#disable-tls-enforcement")
    end

    test "the orphan sweep mode is on Infrastructure", %{conn: conn} do
      view = open(conn, "infrastructure")
      assert has_element?(view, "#sweep-mode-sever_only[aria-pressed='true']")
    end
  end
end
