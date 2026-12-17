defmodule Homelab.BaseDomainBootTest do
  # The base domain the self and hold-page ingresses are written for is always a hostname:
  # an HOMELAB_BASE_DOMAIN that is not one stops the boot, and a blank saved setting is not
  # a value.
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Homelab.Infrastructure
  alias Homelab.Settings

  setup :verify_on_exit!

  describe "config/runtime.exs" do
    setup do
      prev = System.get_env("HOMELAB_BASE_DOMAIN")

      on_exit(fn ->
        if prev,
          do: System.put_env("HOMELAB_BASE_DOMAIN", prev),
          else: System.delete_env("HOMELAB_BASE_DOMAIN")
      end)

      :ok
    end

    for value <- ["", "   ", "/", "https://", "lab", "lab.example.com,www.example.com"] do
      test "an HOMELAB_BASE_DOMAIN of #{inspect(value)} stops the boot, naming it" do
        System.put_env("HOMELAB_BASE_DOMAIN", unquote(value))

        error = assert_raise(RuntimeError, fn -> read_runtime_config() end)
        assert error.message =~ "HOMELAB_BASE_DOMAIN"
        assert error.message =~ inspect(unquote(value))
      end
    end

    # build_from_scratch.sh defaults it to homelab.local; .env.example and the readme give
    # homelab.example.com. docker-compose.prod.yml requires it set (`:?`) and has no default.
    for value <- ["homelab.local", "homelab.example.com"] do
      test "#{value}, which the shipped scripts and examples set, boots" do
        System.put_env("HOMELAB_BASE_DOMAIN", unquote(value))

        assert read_runtime_config()[:homelab][:env_base_domain] == unquote(value)
      end
    end

    test "a pasted URL is kept as its hostname" do
      System.put_env("HOMELAB_BASE_DOMAIN", "https://Lab.Example.com/")

      assert read_runtime_config()[:homelab][:env_base_domain] == "lab.example.com"
    end

    test "an unset HOMELAB_BASE_DOMAIN sets nothing" do
      System.delete_env("HOMELAB_BASE_DOMAIN")

      refute Keyword.has_key?(read_runtime_config()[:homelab], :env_base_domain)
    end
  end

  test "a blank saved base domain is not a base domain" do
    prev = Application.get_env(:homelab, :env_base_domain)
    Application.put_env(:homelab, :env_base_domain, "env.example.test")

    on_exit(fn ->
      Settings.evict("base_domain")

      if prev,
        do: Application.put_env(:homelab, :env_base_domain, prev),
        else: Application.delete_env(:homelab, :env_base_domain)
    end)

    for blank <- ["", "   "] do
      Settings.set("base_domain", blank)
      assert Homelab.Config.base_domain() == "env.example.test"
    end
  end

  describe "the ingresses that use it" do
    setup do
      Process.put(:docker_client, Homelab.Mocks.DockerClient)
      prev_url = Application.get_env(:homelab, :self_service_url)
      prev_ready = Application.get_env(:homelab, :dns_readiness_check)
      Application.put_env(:homelab, :dns_readiness_check, false)
      Settings.set("base_domain", "lab.example.test")

      on_exit(fn ->
        Settings.evict("base_domain")
        restore(:self_service_url, prev_url)
        restore(:dns_readiness_check, prev_ready)
      end)

      :ok
    end

    test "are written for the base domain" do
      Application.put_env(:homelab, :self_service_url, "http://homelab-iab:4000")
      test_pid = self()

      stub(Homelab.Mocks.DockerClient, :upload_archive, fn container, path, tar ->
        send(test_pid, {:upload, container, path, tar})
        :ok
      end)

      assert :ok = Infrastructure.ensure_self_ingress()
      assert :ok = Infrastructure.ensure_hold_ingress()

      assert_received {:upload, "homelab-traefik", "/dynamic", self_tar}
      assert_received {:upload, "homelab-traefik", "/dynamic", hold_tar}
      assert self_tar =~ "Host(`lab.example.test`)"
      assert hold_tar =~ "lab\\.example\\.test"
    end

    test "are skipped, and logged, without a URL back to this container" do
      Application.put_env(:homelab, :self_service_url, "")
      prev_host = System.get_env("HOSTNAME")
      System.delete_env("HOSTNAME")
      on_exit(fn -> if prev_host, do: System.put_env("HOSTNAME", prev_host) end)

      stub(Homelab.Mocks.DockerClient, :upload_archive, fn _c, _p, _t ->
        flunk("nothing should be uploaded without a service URL")
      end)

      log =
        capture_log(fn ->
          assert :ok = Infrastructure.ensure_self_ingress()
          assert :ok = Infrastructure.ensure_hold_ingress()
        end)

      assert log =~ "skipping self-ingress"
      assert log =~ "skipping hold-page ingress"
    end
  end

  defp read_runtime_config do
    Config.Reader.read!(Path.expand("../../config/runtime.exs", __DIR__), env: :test)
  end

  defp restore(key, nil), do: Application.delete_env(:homelab, key)
  defp restore(key, value), do: Application.put_env(:homelab, key, value)
end
