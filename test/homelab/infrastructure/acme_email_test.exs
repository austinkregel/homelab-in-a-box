defmodule Homelab.Infrastructure.AcmeEmailTest do
  @moduledoc """
  The address Traefik registers its Let's Encrypt account with: only the operator sets
  it, it is validated on save, and ACME is held back until it exists.
  """
  # async: false — reads/writes TRAEFIK_DNS_API_TOKEN and the global settings cache.
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Homelab.Infrastructure
  alias Homelab.Services.ActivityLog
  alias Homelab.Settings

  setup :verify_on_exit!

  @env ["CF_DNS_API_TOKEN=cf-token-xyz"]
  @acme_archive "/containers/homelab-traefik/archive?path=%2Fletsencrypt%2Facme.json"

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    prev_token = System.get_env("TRAEFIK_DNS_API_TOKEN")
    System.put_env("TRAEFIK_DNS_API_TOKEN", "cf-token-xyz")

    prev_url = Application.get_env(:homelab, :self_service_url)
    Application.put_env(:homelab, :self_service_url, "http://homelab-iab:4000")

    on_exit(fn ->
      if prev_token,
        do: System.put_env("TRAEFIK_DNS_API_TOKEN", prev_token),
        else: System.delete_env("TRAEFIK_DNS_API_TOKEN")

      if prev_url,
        do: Application.put_env(:homelab, :self_service_url, prev_url),
        else: Application.delete_env(:homelab, :self_service_url)
    end)

    :ok
  end

  describe "put_acme_email/1" do
    test "saves one address, trimmed" do
      assert {:ok, "ops@example.com"} = Infrastructure.put_acme_email("  ops@example.com ")
      assert Settings.get(Infrastructure.acme_email_setting()) == "ops@example.com"
      assert Infrastructure.acme_email() == "ops@example.com"
    end

    for bad <- [
          "",
          "   ",
          "ops",
          "ops@",
          "@example.com",
          "ops@localhost",
          "ops@@example.com",
          "ops@a@example.com",
          "two words@example.com",
          "ops@example.com, other@example.com",
          "ops@https://example.com/",
          "ops@example..com"
        ] do
      test "refuses #{inspect(bad)} and leaves the setting alone" do
        {:ok, _} = Infrastructure.put_acme_email("kept@example.com")

        assert {:error, :invalid_email} = Infrastructure.put_acme_email(unquote(bad))
        assert Infrastructure.acme_email() == "kept@example.com"
      end
    end
  end

  describe "acme_email/0" do
    test "is nil when the operator never set one" do
      assert Infrastructure.acme_email() == nil
    end
  end

  describe "acme_ready?/0" do
    test "holds ACME back with no email, even though the base domain resolves" do
      refute Infrastructure.acme_ready?()
    end

    test "is ready once an email is set and the base domain resolves" do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")

      assert Infrastructure.acme_ready?()
    end
  end

  describe "ensure_traefik/0 Cmd" do
    test "registers with the configured email" do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")

      cmd = created_traefik_cmd()

      assert "--certificatesresolvers.letsencrypt.acme.email=ops@example.com" in cmd
      assert "--certificatesresolvers.letsencrypt.acme.dnschallenge=true" in cmd
    end

    # The address used to fall back to admin@<base domain>, one nobody gave.
    test "with no email, has no ACME email or challenge and no derived address" do
      {cmd, _log} = with_log(&created_traefik_cmd/0)

      refute Enum.any?(cmd, &String.contains?(&1, "acme.email"))
      refute Enum.any?(cmd, &String.contains?(&1, "acme.dnschallenge"))
      refute Enum.any?(cmd, &String.contains?(&1, "admin@"))
    end

    # The email is a new flag, so saving one on an install that is already running
    # Traefik is drift: the proxy is recreated with it.
    test "an email saved while Traefik runs without one recreates the proxy with it" do
      {running_cmd, _log} = with_log(&created_traefik_cmd/0)

      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")

      test_pid = self()
      stub_running_traefik(running_cmd, ["CF_DNS_API_TOKEN=cf-token-xyz"])

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        send(test_pid, {:deleted, path})
        {:ok, %{}}
      end)

      stub_create(test_pid)

      Infrastructure.ensure_traefik()

      assert_received {:deleted, "/containers/old-traefik?force=true"}
      assert_received {:create, body}
      assert "--certificatesresolvers.letsencrypt.acme.email=ops@example.com" in body["Cmd"]
    end
  end

  # An install from before the setting: Traefik registered its account as admin@<base
  # domain> and keeps that account (Traefik reuses a stored account that has an email).
  describe "ensure_traefik/0 on an install whose Traefik already holds an account" do
    setup do
      {:ok, _} = Infrastructure.put_acme_email("admin@lab.example.com")
      {running_cmd, _log} = with_log(&created_traefik_cmd/0)
      :ok = forget_acme_email()

      {:ok, running_cmd: running_cmd}
    end

    test "adopts the account's address, records it, and leaves the proxy running", %{
      running_cmd: running_cmd
    } do
      stub_running_traefik(running_cmd, @env, {:ok, acme_tar(store("admin@lab.example.com"))})
      stub_no_recreate()

      assert {:ok, :already_running} = Infrastructure.ensure_traefik()

      assert_received :acme_json_read
      assert Infrastructure.acme_email() == "admin@lab.example.com"
      assert Settings.get(Infrastructure.acme_email_setting()) == "admin@lab.example.com"
      refute_received {:deleted, _}

      assert Enum.any?(
               ActivityLog.recent(),
               &(&1.message =~ "Adopted admin@lab.example.com as the ACME email")
             )
    end

    test "an operator's later address replaces it, and the account is not read again", %{
      running_cmd: running_cmd
    } do
      stub_running_traefik(running_cmd, @env, {:ok, acme_tar(store("admin@lab.example.com"))})
      stub_no_recreate()
      {:ok, :already_running} = Infrastructure.ensure_traefik()
      assert_received :acme_json_read

      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")

      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
        send(test_pid, {:deleted, path})
        {:ok, %{}}
      end)

      stub_create(test_pid)

      Infrastructure.ensure_traefik()

      refute_received :acme_json_read
      assert Infrastructure.acme_email() == "ops@example.com"
      assert_received {:deleted, "/containers/old-traefik?force=true"}
      assert_received {:create, body}
      assert "--certificatesresolvers.letsencrypt.acme.email=ops@example.com" in body["Cmd"]
    end

    test "an account Traefik registered with no contact has nothing to adopt", %{
      running_cmd: running_cmd
    } do
      stub_running_traefik(running_cmd, @env, {:ok, acme_tar(store(""))})
      stub_no_recreate()

      {_result, _log} = with_log(&Infrastructure.ensure_traefik/0)

      assert_received :acme_json_read
      assert Infrastructure.acme_email() == nil
    end

    test "an empty acme.json has nothing to adopt", %{running_cmd: running_cmd} do
      stub_running_traefik(running_cmd, @env, {:ok, acme_tar("")})
      stub_no_recreate()

      {_result, _log} = with_log(&Infrastructure.ensure_traefik/0)

      assert Infrastructure.acme_email() == nil
    end

    test "an acme.json Docker cannot hand over fails the ensure with a named error", %{
      running_cmd: running_cmd
    } do
      stub_running_traefik(running_cmd, @env, {:error, {:connection_error, :econnrefused}})
      stub_no_recreate()

      assert {:error, {:acme_account_unreadable, {:connection_error, :econnrefused}}} =
               Infrastructure.ensure_traefik()

      assert Infrastructure.acme_email() == nil
      refute_received {:deleted, _}
      refute_received {:create, _}
    end

    test "an acme.json that is not JSON fails the ensure with a named error", %{
      running_cmd: running_cmd
    } do
      stub_running_traefik(running_cmd, @env, {:ok, acme_tar("{not json")})
      stub_no_recreate()

      assert {:error, {:acme_account_unparseable, {:not_json, 1}}} =
               Infrastructure.ensure_traefik()

      assert Infrastructure.acme_email() == nil
      refute_received {:create, _}
    end

    test "no error has any of what is in acme.json, which holds private keys", %{
      running_cmd: running_cmd
    } do
      stub_no_recreate()

      certificates = %{"Certificates" => [%{"key" => "PRIVATE"}]}

      for answer <- [
            acme_tar(~s({"letsencrypt": {"Certificates": [{"key": "PRIVATE"}]}, )),
            acme_tar(Jason.encode!(["PRIVATE"])),
            acme_tar(Jason.encode!(%{"letsencrypt" => Map.put(certificates, "Account", "x")})),
            acme_tar(Jason.encode!(%{"letsencrypt" => ["PRIVATE"]})),
            %{"key" => "PRIVATE"}
          ] do
        stub_running_traefik(running_cmd, @env, {:ok, answer})

        {result, log} = with_log(&Infrastructure.ensure_traefik/0)
        assert {:error, {:acme_account_unparseable, _reason}} = result
        refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE"
        refute log =~ "PRIVATE"
      end
    end

    test "an archive that is not a tar fails the ensure with a named error", %{
      running_cmd: running_cmd
    } do
      stub_running_traefik(running_cmd, @env, {:ok, "definitely not a tar archive"})
      stub_no_recreate()

      assert {:error, {:acme_account_unparseable, _reason}} = Infrastructure.ensure_traefik()
      assert Infrastructure.acme_email() == nil
    end

    test "an account address the setting would refuse fails with a named error", %{
      running_cmd: running_cmd
    } do
      stub_running_traefik(running_cmd, @env, {:ok, acme_tar(store("admin@localhost"))})
      stub_no_recreate()

      assert {:error, {:acme_account_email_invalid, "admin@localhost"}} =
               Infrastructure.ensure_traefik()

      assert Infrastructure.acme_email() == nil
    end
  end

  describe "ensure_traefik/0 on an install with no account" do
    test "no Traefik container: nothing to adopt, and ACME stays held back" do
      {cmd, _log} = with_log(&created_traefik_cmd/0)

      assert Infrastructure.acme_email() == nil
      refute Enum.any?(cmd, &String.contains?(&1, "acme.email"))
    end

    test "a Traefik with no acme.json: nothing to adopt, and ACME stays held back" do
      {running_cmd, _log} = with_log(&created_traefik_cmd/0)
      stub_running_traefik(running_cmd, @env, {:error, {:not_found, %{"message" => "no file"}}})
      stub_no_recreate()

      assert {{:ok, :already_running}, _log} = with_log(&Infrastructure.ensure_traefik/0)

      assert_received :acme_json_read
      assert Infrastructure.acme_email() == nil
    end
  end

  describe "self_ingress_yaml/2" do
    test "has no TLS router while no email is set and HTTPS is not enforced" do
      {yaml, _log} =
        with_log(fn -> Infrastructure.self_ingress_yaml("lab.example.com", "http://h:4000") end)

      refute yaml =~ "certResolver"
      assert yaml =~ "- web"
    end

    test "has the TLS router once an email is set" do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")

      yaml = Infrastructure.self_ingress_yaml("lab.example.com", "http://h:4000")

      assert yaml =~ "certResolver: letsencrypt"
    end
  end

  defp forget_acme_email do
    key = Infrastructure.acme_email_setting()
    Settings.delete(key)
    Settings.evict(key)
  end

  # Traefik's store: resolver name -> account and certificates.
  defp store(email) do
    Jason.encode!(%{
      "letsencrypt" => %{
        "Account" => %{
          "Email" => email,
          "Registration" => %{
            "body" => %{"status" => "valid"},
            "uri" => "https://acme-v02.api.letsencrypt.org/acme/acct/1"
          },
          "PrivateKey" => "key"
        },
        "Certificates" => []
      }
    })
  end

  # What the daemon's archive endpoint returns: a tar holding the one file.
  defp acme_tar(contents) do
    dir = Path.join(System.tmp_dir!(), "acme-email-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    file = Path.join(dir, "acme.json")
    tar = Path.join(dir, "acme.tar")

    try do
      File.write!(file, contents)
      :ok = :erl_tar.create(String.to_charlist(tar), [{~c"acme.json", String.to_charlist(file)}])
      File.read!(tar)
    after
      File.rm_rf!(dir)
    end
  end

  defp stub_no_recreate do
    test_pid = self()

    stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
      send(test_pid, {:deleted, path})
      {:ok, %{}}
    end)

    stub_create(test_pid)
  end

  # A running Traefik with `cmd`, whose `acme.json` read answers `archive_reply`. It is
  # `old-traefik`, and holds the name `homelab-traefik` until it is renamed aside; the one
  # created in its place, `traefik-id`, runs.
  defp stub_running_traefik(cmd, env, archive_reply \\ {:error, {:not_found, %{}}}) do
    test_pid = self()
    Process.put(:traefik_name_held, true)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

      "/networks?filters=" <> _route_networks, _opts ->
        {:ok, []}

      "/containers/homelab-traefik/json", _opts ->
        {:ok,
         %{
           "Id" => "old-traefik",
           "State" => %{"Running" => true},
           "HostConfig" => %{"RestartPolicy" => %{"Name" => "unless-stopped"}},
           "Config" => %{"Cmd" => cmd, "Env" => env},
           "NetworkSettings" => %{
             "Networks" => %{"homelab-iab-internal" => %{}},
             "Ports" => %{
               "80/tcp" => [%{"HostIp" => "0.0.0.0", "HostPort" => "80"}],
               "443/tcp" => [%{"HostIp" => "0.0.0.0", "HostPort" => "443"}]
             }
           }
         }}

      "/containers/traefik-id/json", _opts ->
        {:ok, %{"State" => %{"Running" => true}}}

      @acme_archive, _opts ->
        send(test_pid, :acme_json_read)
        archive_reply

      _path, _opts ->
        {:error, {:not_found, %{}}}
    end)

    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    stub(Homelab.Mocks.DockerClient, :upload_archive, fn _name, _path, _tar -> :ok end)
  end

  defp stub_create(test_pid) do
    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      cond do
        path == "/containers/create?name=homelab-traefik" and Process.get(:traefik_name_held) ->
          {:error, {:conflict, %{"message" => "name in use"}}}

        path == "/containers/create?name=homelab-traefik" ->
          send(test_pid, {:create, body})
          {:ok, %{"Id" => "traefik-id"}}

        path == "/containers/old-traefik/rename?name=homelab-traefik-previous" ->
          Process.delete(:traefik_name_held)
          {:ok, %{}}

        true ->
          {:ok, %{}}
      end
    end)
  end

  # Drives `ensure_traefik/0` down the create path and returns the Cmd Traefik was
  # created with.
  defp created_traefik_cmd do
    test_pid = self()

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
      _path, _opts -> {:error, {:not_found, %{}}}
    end)

    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    stub(Homelab.Mocks.DockerClient, :upload_archive, fn _name, _path, _tar -> :ok end)
    stub_create(test_pid)

    Infrastructure.ensure_traefik()

    assert_received {:create, body}
    body["Cmd"]
  end
end
