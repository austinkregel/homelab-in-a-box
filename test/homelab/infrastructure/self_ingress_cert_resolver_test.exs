defmodule Homelab.Infrastructure.SelfIngressCertResolverTest do
  @moduledoc """
  Whether the plane's own TLS router, in the dynamic-config file `ensure_self_ingress/0`
  writes, names the `letsencrypt` certificate resolver.

  Traefik is given that resolver only while `Infrastructure.acme_ready?/0` holds
  (`acme_cmd/1`), and a router naming a resolver Traefik does not have makes it log
  "Router uses a nonexistent certificate resolver" on every configuration reload. Once
  HTTPS is enforced the TLS router is the plane's only route, so it stays even while
  ACME is held back, and then it must name no resolver.

  `async: false`: `:base_domain` and `:dns_readiness_check` are global app env.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog

  alias Homelab.Infrastructure

  setup do
    previous =
      Map.new([:base_domain, :dns_readiness_check], fn key ->
        {key, Application.fetch_env(:homelab, key)}
      end)

    Application.put_env(:homelab, :base_domain, "lab.example.com")

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:homelab, key, value)
          :error -> Application.delete_env(:homelab, key)
        end
      end
    end)

    :ok
  end

  defp domain_resolves(answer), do: Application.put_env(:homelab, :dns_readiness_check, answer)

  defp yaml, do: Infrastructure.self_ingress_yaml("lab.example.com", "http://h:4000")

  describe "with HTTPS enforced" do
    setup do
      :ok = Infrastructure.enforce_tls!()
      :ok
    end

    test "keeps the TLS router but names no resolver while no ACME email is set" do
      domain_resolves(true)

      {yaml, _log} = with_log(&yaml/0)

      assert yaml =~ "- websecure"
      assert yaml =~ "- \"*.lab.example.com\""
      refute yaml =~ "homelab-http:"
      refute yaml =~ "certResolver"
    end

    test "keeps the TLS router but names no resolver while the base domain does not resolve" do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
      domain_resolves(false)

      {yaml, _log} = with_log(&yaml/0)

      assert yaml =~ "- websecure"
      refute yaml =~ "certResolver"
    end

    test "names letsencrypt once ACME is ready" do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
      domain_resolves(true)

      assert yaml() =~ "certResolver: letsencrypt"
    end
  end

  describe "with HTTPS not enforced" do
    test "names letsencrypt on the TLS router beside the plain one once ACME is ready" do
      {:ok, _} = Infrastructure.put_acme_email("ops@example.com")
      domain_resolves(true)

      yaml = yaml()

      assert yaml =~ "homelab-http:"
      assert yaml =~ "certResolver: letsencrypt"
    end

    test "has only the plain router while ACME is held back" do
      domain_resolves(true)

      {yaml, _log} = with_log(&yaml/0)

      assert yaml =~ "homelab-http:"
      refute yaml =~ "- websecure"
      refute yaml =~ "certResolver"
    end
  end

  describe "given the decisions as options" do
    test "asks neither the settings nor DNS" do
      domain_resolves(fn _ -> flunk("asked DNS") end)

      yaml =
        Infrastructure.self_ingress_yaml("lab.example.com", "http://h:4000",
          acme_ready?: false,
          tls_enforced?: true
        )

      assert yaml =~ "- websecure"
      refute yaml =~ "certResolver"
    end

    test "rejects an unknown option" do
      assert_raise ArgumentError, fn ->
        Infrastructure.self_ingress_yaml("lab.example.com", "http://h:4000", tls?: true)
      end
    end
  end
end
