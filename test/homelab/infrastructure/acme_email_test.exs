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
  alias Homelab.Settings

  setup :verify_on_exit!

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

      assert_received {:deleted, "/containers/homelab-traefik?force=true"}
      assert_received {:create, body}
      assert "--certificatesresolvers.letsencrypt.acme.email=ops@example.com" in body["Cmd"]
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

  defp stub_running_traefik(cmd, env) do
    stub(Homelab.Mocks.DockerClient, :get, fn
      "/containers/homelab-traefik/json", _opts ->
        {:ok, %{"State" => %{"Running" => true}, "Config" => %{"Cmd" => cmd, "Env" => env}}}

      _path, _opts ->
        {:error, {:not_found, %{}}}
    end)

    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    stub(Homelab.Mocks.DockerClient, :upload_archive, fn _name, _path, _tar -> :ok end)
  end

  defp stub_create(test_pid) do
    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      if path == "/containers/create?name=homelab-traefik" do
        send(test_pid, {:create, body})
        {:ok, %{"Id" => "traefik-id"}}
      else
        {:ok, %{}}
      end
    end)
  end

  # Drives `ensure_traefik/0` down the create path and returns the Cmd Traefik was
  # created with.
  defp created_traefik_cmd do
    test_pid = self()

    stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, {:not_found, %{}}} end)
    stub(Homelab.Mocks.DockerClient, :post_stream, fn _path, _opts -> :ok end)
    stub(Homelab.Mocks.DockerClient, :upload_archive, fn _name, _path, _tar -> :ok end)
    stub_create(test_pid)

    Infrastructure.ensure_traefik()

    assert_received {:create, body}
    body["Cmd"]
  end
end
