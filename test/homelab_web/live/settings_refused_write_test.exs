defmodule HomelabWeb.SettingsRefusedWriteTest do
  @moduledoc """
  Every save on the Settings page either lands or says which setting was refused and
  why, and never reports success. A group's settings are saved together or not at all.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Backups.Keys, as: BackupKeys
  alias Homelab.Mocks.DockerClient
  alias Homelab.RefusedSettingWrites
  alias Homelab.Settings

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker_engine" end)
    |> stub(:display_name, fn -> "Docker Engine" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    {:ok, _} = Settings.set("instance_name", "Test Lab")
    {:ok, _} = Settings.set("base_domain", "lab.test.local")
    on_exit(fn -> Settings.reset_cache() end)
    :ok
  end

  defp open(conn, section) do
    {:ok, view, _html} = live(conn, ~p"/settings?section=#{section}")
    view
  end

  defp assert_refused(view, key) do
    assert has_element?(view, "#flash-error", key)
    assert has_element?(view, "#flash-error", "has already been taken")
    refute has_element?(view, "#flash-info")
  end

  defp save(view, params), do: render_submit(view, "save_settings", params)

  describe "General" do
    for key <- ["instance_name", "base_domain", "wildcard_domains"] do
      test "a refused #{key} saves none of the group", %{conn: conn} do
        RefusedSettingWrites.refuse!([unquote(key)])
        view = open(conn, "general")

        save(view, %{
          "general" => %{
            "instance_name" => "Lab North",
            "base_domain" => "north.example.com",
            "wildcard_domains" => "apps.north.example.com"
          }
        })

        assert_refused(view, unquote(key))
        assert Settings.get("instance_name") == "Test Lab"
        assert Settings.get("base_domain") == "lab.test.local"
        assert Settings.get("wildcard_domains") == nil
        assert has_element?(view, "#settings-savebar", "Instance name")
      end
    end
  end

  describe "Authentication" do
    setup do
      bypass = Bypass.open()
      issuer = "http://localhost:#{bypass.port}"

      Bypass.stub(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            "issuer" => issuer,
            "authorization_endpoint" => "#{issuer}/authorize",
            "token_endpoint" => "#{issuer}/token",
            "userinfo_endpoint" => "#{issuer}/userinfo",
            "jwks_uri" => "#{issuer}/jwks",
            "grant_types_supported" => ["authorization_code", "refresh_token"],
            "scopes_supported" => ["openid", "email", "profile"],
            "response_types_supported" => ["code"]
          })
        )
      end)

      {:ok, issuer: issuer}
    end

    for key <- ["oidc_issuer", "oidc_client_id", "oidc_client_secret"] do
      test "a refused #{key} saves none of the OIDC settings", %{conn: conn, issuer: issuer} do
        RefusedSettingWrites.refuse!([unquote(key)])
        view = open(conn, "authentication")

        save(view, %{
          "oidc" => %{"issuer" => issuer, "client_id" => "hiab", "client_secret" => "s3cret"}
        })

        assert_refused(view, unquote(key))
        assert Settings.get("oidc_issuer") == nil
        assert Settings.get("oidc_client_id") == nil
        assert Settings.get("oidc_client_secret") == nil
      end
    end

    test "a refused forward_auth_address is shown as refused", %{conn: conn} do
      RefusedSettingWrites.refuse!(["forward_auth_address"])
      view = open(conn, "authentication")

      save(view, %{"forward_auth" => %{"forward_auth_address" => "http://auth:9000/check"}})

      assert_refused(view, "forward_auth_address")
      assert Settings.get("forward_auth_address") == nil
    end
  end

  describe "Infrastructure" do
    for key <- ["adoption_root", "managed_root"] do
      test "a refused #{key} is shown as refused", %{conn: conn} do
        RefusedSettingWrites.refuse!([unquote(key)])
        view = open(conn, "infrastructure")

        save(view, %{"storage" => %{unquote(key) => "/srv/homelab"}})

        assert_refused(view, unquote(key))
        assert Settings.get(unquote(key)) == nil
      end
    end

    test "a refused gateway is shown as refused", %{conn: conn} do
      RefusedSettingWrites.refuse!(["gateway"])
      view = open(conn, "infrastructure")

      render_click(view, "save_gateway", %{"driver" => "traefik"})

      assert_refused(view, "gateway")
      assert Settings.get("gateway") == nil
    end

    test "a refused sweep mode is shown as refused", %{conn: conn} do
      RefusedSettingWrites.refuse!(["reconciler_sweep_mode"])
      view = open(conn, "infrastructure")

      render_click(view, "save_sweep_mode", %{"mode" => "armed"})

      assert_refused(view, "reconciler_sweep_mode")
      assert Settings.get("reconciler_sweep_mode") == nil
    end
  end

  describe "DNS & Domains" do
    # A value, a secret and a checkbox: the three kinds of field the group writes.
    for key <- ["pihole_url", "cloudflare_api_token", "unifi_skip_tls_verify"] do
      test "a refused #{key} saves none of the group", %{conn: conn} do
        RefusedSettingWrites.refuse!([unquote(key)])
        view = open(conn, "dns")

        save(view, %{
          "dns" => %{
            "pihole_url" => "http://pihole.lan",
            "cloudflare_api_token" => "cf-token",
            "unifi_skip_tls_verify" => "true",
            "unifi_site" => "lab"
          }
        })

        assert_refused(view, unquote(key))
        assert Settings.get(unquote(key)) == nil
        assert Settings.get("unifi_site") == nil
      end
    end
  end

  describe "Registry" do
    for key <- ["registry_username", "registry_password"] do
      test "a refused #{key} saves neither credential", %{conn: conn} do
        RefusedSettingWrites.refuse!([unquote(key)])
        view = open(conn, "registry")

        save(view, %{"registry" => %{"username" => "bob", "password" => "s3cret"}})

        assert_refused(view, unquote(key))
        assert Settings.get("registry_username") == nil
        assert Settings.get("registry_password") == nil
      end
    end

    test "a refused registry_host_ip is shown as refused", %{conn: conn} do
      {:ok, _} = Settings.set("registry_username", "bob")
      RefusedSettingWrites.refuse!(["registry_host_ip"])
      view = open(conn, "registry")

      save(view, %{"registry" => %{"host_ip" => "203.0.113.9"}})

      assert_refused(view, "registry_host_ip")
      assert Settings.get("registry_host_ip") == nil
    end

    test "a refused registry_mirror_enabled is shown as refused", %{conn: conn} do
      {:ok, _} = Settings.set("registry_username", "bob")
      RefusedSettingWrites.refuse!(["registry_mirror_enabled"])
      view = open(conn, "registry")

      save(view, %{"registry" => %{"mirror_enabled" => "true"}})

      assert_refused(view, "registry_mirror_enabled")
      assert Settings.get("registry_mirror_enabled") == nil
    end

    test "enabling, when registry_enabled is refused, provisions nothing", %{conn: conn} do
      RefusedSettingWrites.refuse!(["registry_enabled"])
      view = open(conn, "registry")

      render_click(view, "enable_registry", %{})

      assert_refused(view, "registry_enabled")
      assert Settings.get("registry_enabled") == nil
    end

    test "enabling that fails says so when registry_enabled cannot be put back",
         %{conn: conn} do
      RefusedSettingWrites.refuse!(["registry_enabled"], value: "false")
      view = open(conn, "registry")

      render_click(view, "enable_registry", %{})

      assert has_element?(view, "#flash-error", "Set a username and password")
      assert has_element?(view, "#flash-error", "registry_enabled")
      assert has_element?(view, "#flash-error", "has already been taken")
      assert Settings.get("registry_enabled") == "true"
    end

    test "disabling says so when registry_enabled is refused", %{conn: conn} do
      prev_client = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, DockerClient)
      on_exit(fn -> Application.put_env(:homelab, :docker_client, prev_client) end)

      stub(DockerClient, :get, fn _path, _opts -> {:error, {:not_found, %{}}} end)
      stub(DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)

      {:ok, _} = Settings.set("registry_enabled", "true")
      RefusedSettingWrites.refuse!(["registry_enabled"])
      view = open(conn, "registry")

      render_click(view, "disable_registry", %{})

      assert_refused(view, "registry_enabled")
      assert Settings.get("registry_enabled") == "true"
    end
  end

  describe "Registry, while it runs" do
    setup do
      prev_client = Application.get_env(:homelab, :docker_client)
      Application.put_env(:homelab, :docker_client, DockerClient)
      on_exit(fn -> Application.put_env(:homelab, :docker_client, prev_client) end)

      {:ok, _} = Settings.set("registry_enabled", "true")
      {:ok, _} = Settings.set("registry_username", "alice")
      {:ok, _} = Settings.set("registry_password", "old-pass", encrypt: true)
      :ok
    end

    test "credentials the registry was re-provisioned with but that were refused say so",
         %{conn: conn} do
      provision_succeeds()
      RefusedSettingWrites.refuse!(["registry_password"])
      view = open(conn, "registry")

      save(view, %{"registry" => %{"password" => "new-pass"}})

      assert_refused(view, "registry_password")
      assert has_element?(view, "#flash-error", "re-provisioned with the new credentials")
      assert Settings.get("registry_password") == "old-pass"
    end

    test "a mirror that was started but whose setting was refused says so", %{conn: conn} do
      stub(DockerClient, :get, fn
        "/info", _opts -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
        _path, _opts -> {:error, {:not_found, %{}}}
      end)

      stub(DockerClient, :post_stream, fn _path, _opts -> :ok end)
      stub(DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)

      stub(DockerClient, :post, fn path, _body, _opts ->
        if String.starts_with?(path, "/containers/create"),
          do: {:ok, %{"Id" => "proxy-1"}},
          else: {:ok, %{}}
      end)

      RefusedSettingWrites.refuse!(["registry_mirror_enabled"])
      view = open(conn, "registry")

      save(view, %{"registry" => %{"mirror_enabled" => "true"}})

      assert_refused(view, "registry_mirror_enabled")
      assert has_element?(view, "#flash-error", "The mirror was started")
      assert Settings.get("registry_mirror_enabled") == nil
    end

    # Every Docker call `Registry.ensure_registry/1` makes, answered as a working daemon.
    defp provision_succeeds do
      line = "user:$2y$05$abcdefghijklmnopqrstuv"
      framed = <<1, 0, 0, 0, byte_size(line)::32>> <> line

      stub(DockerClient, :get, fn
        "/containers/homelab-traefik/json", _opts ->
          {:ok,
           %{
             "Id" => "traefik-1",
             "NetworkSettings" => %{"Networks" => %{"homelab-iab-internal" => %{}}}
           }}

        "/containers/homelab-registry-previous/json", _opts ->
          {:error, {:not_found, %{}}}

        path, _opts ->
          if path =~ "/logs?stdout=true", do: {:ok, framed}, else: {:ok, %{}}
      end)

      stub(DockerClient, :post_stream, fn _path, _opts -> :ok end)
      stub(DockerClient, :delete, fn _path, _opts -> {:ok, %{}} end)
      stub(DockerClient, :upload_archive, fn _container, _path, _tar -> :ok end)

      stub(DockerClient, :post, fn path, _body, _opts ->
        cond do
          path == "/containers/create" -> {:ok, %{"Id" => "htp-1"}}
          path == "/containers/create?name=homelab-registry" -> {:ok, %{"Id" => "reg-1"}}
          String.ends_with?(path, "/wait") -> {:ok, %{"StatusCode" => 0}}
          true -> {:ok, %{}}
        end
      end)
    end
  end

  describe "Registries" do
    for {key, params} <- [
          {"ghcr_token", %{"ghcr_token" => "ghp_token", "ghcr_username" => "octo"}},
          {"ghcr_username", %{"ghcr_token" => "ghp_token", "ghcr_username" => "octo"}},
          {"ecr_access_key",
           %{"ecr_access_key" => "AKIA", "ecr_secret_key" => "s", "ecr_region" => "us-east-1"}},
          {"ecr_secret_key",
           %{"ecr_access_key" => "AKIA", "ecr_secret_key" => "s", "ecr_region" => "us-east-1"}},
          {"ecr_region",
           %{"ecr_access_key" => "AKIA", "ecr_secret_key" => "s", "ecr_region" => "us-east-1"}},
          {"docker_hub_token", %{"docker_hub_token" => "dckr_token"}}
        ] do
      test "a refused #{key} saves none of its group", %{conn: conn} do
        RefusedSettingWrites.refuse!([unquote(key)])
        view = open(conn, "registries")

        save(view, %{"registry" => unquote(Macro.escape(params))})

        assert_refused(view, unquote(key))

        for key <- Map.keys(unquote(Macro.escape(params))) do
          assert Settings.get(key) == nil, "#{key} was saved"
        end
      end
    end
  end

  describe "Catalog" do
    test "a refused enabled_catalogs is shown as refused", %{conn: conn} do
      RefusedSettingWrites.refuse!(["enabled_catalogs"])
      view = open(conn, "catalog")

      render_click(view, "toggle_catalog", %{"id" => "curated"})

      assert_refused(view, "enabled_catalogs")
      assert Settings.get("enabled_catalogs") == nil
    end
  end

  describe "Backups" do
    for key <- ["backup_target_kind", "backup_compression", "backup_root"] do
      test "a refused #{key} saves none of the local-disk destination", %{conn: conn} do
        RefusedSettingWrites.refuse!([unquote(key)])
        view = open(conn, "backups")

        save(view, %{
          "target" => %{
            "kind" => "local_disk",
            "root" => "/media/backups",
            "compression" => "none"
          }
        })

        assert_refused(view, unquote(key))
        assert Settings.get("backup_target_kind") == nil
        assert Settings.get("backup_compression") == nil
        assert Settings.get("backup_root") == nil
      end
    end

    for key <- [
          "backup_s3_endpoint",
          "backup_s3_bucket",
          "backup_s3_region",
          "backup_s3_prefix",
          "backup_s3_access_key_id",
          "backup_s3_storage_class",
          "backup_s3_secret_access_key"
        ] do
      test "a refused #{key} saves none of the S3 destination", %{conn: conn} do
        RefusedSettingWrites.refuse!([unquote(key)])
        view = open(conn, "backups")

        save(view, %{
          "target" => %{
            "kind" => "s3",
            "compression" => "gzip",
            "s3_endpoint" => "https://s3.example.test",
            "s3_bucket" => "homelab",
            "s3_region" => "eu-west-1",
            "s3_prefix" => "lab",
            "s3_access_key_id" => "AKIDEXAMPLE",
            "s3_storage_class" => "STANDARD",
            "s3_secret_access_key" => "s3cr3t"
          }
        })

        assert_refused(view, unquote(key))
        assert Settings.get("backup_target_kind") == nil
        assert Settings.get("backup_s3_bucket") == nil
        assert Settings.get("backup_s3_secret_access_key") == nil
      end
    end

    test "a refused escrow confirmation is shown as refused", %{conn: conn} do
      dir = Path.join(System.tmp_dir!(), "hiab-refused-#{System.unique_integer([:positive])}")
      prev = System.get_env("HOMELAB_SECRETS_DIR")
      System.put_env("HOMELAB_SECRETS_DIR", dir)

      on_exit(fn ->
        if prev,
          do: System.put_env("HOMELAB_SECRETS_DIR", prev),
          else: System.delete_env("HOMELAB_SECRETS_DIR")

        File.rm_rf(dir)
      end)

      BackupKeys.ensure!()
      RefusedSettingWrites.refuse!(["backup_recovery_key_escrowed"])
      view = open(conn, "backups")
      render_click(view, "reveal_recovery_key")

      render_click(view, "confirm_recovery_key_escrow")

      assert_refused(view, "backup_recovery_key_escrowed")
      refute BackupKeys.escrowed?()
      assert has_element?(view, "#confirm-recovery-key-escrow")
    end
  end
end
