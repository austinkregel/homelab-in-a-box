defmodule Homelab.Catalog.Enrichers.InfraDetectorTest do
  use Homelab.DataCase, async: false

  alias Homelab.Catalog.Enrichers.InfraDetector
  alias Homelab.Deployments.NetworkRange

  setup do
    Homelab.Settings.init_cache()
    :ok
  end

  describe "detect/2" do
    test "detects proxy-related env vars" do
      env = [%{"key" => "TRUSTED_PROXIES", "value" => ""}]
      results = InfraDetector.detect(env)
      proxy = Enum.find(results, &(&1.id == :proxy))
      assert proxy != nil
      assert map_size(proxy.fills) > 0
    end

    test "detects app URL env vars with domain" do
      env = [%{"key" => "APP_URL", "value" => ""}]
      results = InfraDetector.detect(env, domain: "myapp.example.com")
      url = Enum.find(results, &(&1.id == :app_url))
      assert url != nil
      assert url.fills["APP_URL"] =~ "myapp.example.com"
    end

    test "detects timezone env vars" do
      env = [%{"key" => "TZ", "value" => ""}]
      results = InfraDetector.detect(env)
      tz = Enum.find(results, &(&1.id == :timezone))
      assert tz != nil
      assert is_binary(tz.fills["TZ"])
    end

    test "skips env vars that already have values" do
      env = [%{"key" => "APP_URL", "value" => "https://already-set.com"}]
      results = InfraDetector.detect(env)
      assert results == [] || Enum.all?(results, &(&1.fills == %{}))
    end

    test "returns empty for unrelated env vars" do
      env = [%{"key" => "MY_CUSTOM_VAR", "value" => ""}]
      assert InfraDetector.detect(env) == []
    end

    test "detects multiple categories simultaneously" do
      env = [
        %{"key" => "TRUSTED_PROXIES", "value" => ""},
        %{"key" => "APP_URL", "value" => ""},
        %{"key" => "TZ", "value" => ""}
      ]

      results = InfraDetector.detect(env, domain: "test.local")
      ids = Enum.map(results, & &1.id)
      assert :proxy in ids
      assert :app_url in ids
      assert :timezone in ids
    end

    test "detects OIDC env vars" do
      Homelab.Settings.set("oidc_issuer", "https://auth.example.com")
      Homelab.Settings.set("oidc_client_id", "my-client")
      Homelab.Settings.set("oidc_client_secret", "my-secret")

      env = [
        %{"key" => "OIDC_ISSUER", "value" => ""},
        %{"key" => "OIDC_CLIENT_ID", "value" => ""},
        %{"key" => "OIDC_CLIENT_SECRET", "value" => ""}
      ]

      results = InfraDetector.detect(env)
      oidc = Enum.find(results, &(&1.id == :oidc))
      assert oidc != nil
    end

    test "never suggests HIAB's own OIDC client for an app" do
      Homelab.Settings.set("oidc_issuer", "https://auth.example.com")
      Homelab.Settings.set("oidc_client_id", "hiab-client")
      Homelab.Settings.set("oidc_client_secret", "hiab-secret", encrypt: true)

      env = [
        %{"key" => "OIDC_ISSUER", "value" => ""},
        %{"key" => "OIDC_CLIENT_ID", "value" => ""},
        %{"key" => "OIDC_CLIENT_SECRET", "value" => ""},
        %{"key" => "OAUTH_SECRET", "value" => ""},
        %{"key" => "SSO_SIGNING_KEY", "value" => ""}
      ]

      oidc = env |> InfraDetector.detect() |> Enum.find(&(&1.id == :oidc))

      assert oidc.all_fills == %{"OIDC_ISSUER" => "https://auth.example.com"}
      refute oidc.all_fills |> Map.values() |> Enum.any?(&(&1 in ["hiab-client", "hiab-secret"]))
    end

    test "fills discovery keys with the discovery document's URL" do
      Homelab.Settings.set("oidc_issuer", "https://auth.example.com/")

      env = [
        %{"key" => "OIDC_DISCOVERY_URL", "value" => ""},
        %{"key" => "OIDC_WELL_KNOWN", "value" => ""}
      ]

      oidc = env |> InfraDetector.detect() |> Enum.find(&(&1.id == :oidc))
      url = "https://auth.example.com/.well-known/openid-configuration"

      assert oidc.all_fills == %{"OIDC_DISCOVERY_URL" => url, "OIDC_WELL_KNOWN" => url}
    end

    test "fills authorize keys with the authorization endpoint from discovery" do
      Homelab.Settings.set("oidc_issuer", "https://auth.example.com")

      discovery = %Homelab.Auth.OidcDiscovery{
        authorization_endpoint: "https://auth.example.com/application/o/authorize/"
      }

      env = [
        %{"key" => "OAUTH_AUTHORIZE_URL", "value" => ""},
        %{"key" => "OIDC_AUTHORIZATION_ENDPOINT", "value" => ""},
        %{"key" => "OIDC_AUTHORIZED_GROUPS", "value" => ""}
      ]

      oidc =
        env
        |> InfraDetector.detect(oidc_discovery: {:ok, discovery})
        |> Enum.find(&(&1.id == :oidc))

      assert oidc.all_fills == %{
               "OAUTH_AUTHORIZE_URL" => "https://auth.example.com/application/o/authorize/",
               "OIDC_AUTHORIZATION_ENDPOINT" =>
                 "https://auth.example.com/application/o/authorize/"
             }
    end

    test "a blank issuer offers no OIDC suggestion" do
      Homelab.Settings.set("oidc_issuer", "")

      env = [
        %{"key" => "OIDC_ISSUER", "value" => ""},
        %{"key" => "OIDC_DISCOVERY_URL", "value" => ""}
      ]

      refute env |> InfraDetector.detect() |> Enum.any?(&(&1.id == :oidc))
    end

    test "says why an authorize key is unfilled when discovery failed" do
      Homelab.Settings.set("oidc_issuer", "https://auth.example.com")

      env = [
        %{"key" => "OIDC_ISSUER", "value" => ""},
        %{"key" => "OAUTH_AUTHORIZE_URL", "value" => ""}
      ]

      oidc =
        env
        |> InfraDetector.detect(oidc_discovery: {:error, {:refused, 404, ""}})
        |> Enum.find(&(&1.id == :oidc))

      assert oidc.all_fills == %{"OIDC_ISSUER" => "https://auth.example.com"}
      assert oidc.description =~ "HTTP 404"
    end

    test "detects mail env vars" do
      env = [
        %{"key" => "MAIL_HOST", "value" => ""},
        %{"key" => "MAIL_PORT", "value" => ""},
        %{"key" => "MAIL_FROM", "value" => ""}
      ]

      results = InfraDetector.detect(env)
      mail = Enum.find(results, &(&1.id == :mail))
      assert mail != nil
      assert map_size(mail.fills) > 0
    end

    test "includes matched_keys in results" do
      env = [
        %{"key" => "TRUSTED_PROXIES", "value" => ""},
        %{"key" => "REAL_IP_FROM", "value" => ""}
      ]

      results = InfraDetector.detect(env)
      proxy = Enum.find(results, &(&1.id == :proxy))
      assert "TRUSTED_PROXIES" in proxy.matched_keys
      assert "REAL_IP_FROM" in proxy.matched_keys
    end

    test "includes all_fills for both empty and filled vars" do
      env = [
        %{"key" => "APP_URL", "value" => "https://existing.com"},
        %{"key" => "BASE_URL", "value" => ""}
      ]

      results = InfraDetector.detect(env, domain: "test.local")
      url = Enum.find(results, &(&1.id == :app_url))
      assert url != nil
      assert Map.has_key?(url.all_fills, "APP_URL")
      assert Map.has_key?(url.all_fills, "BASE_URL")
      refute Map.has_key?(url.fills, "APP_URL")
      assert Map.has_key?(url.fills, "BASE_URL")
    end
  end

  describe "resolve_proxy/3" do
    @trust ["TRUSTED_PROXIES", "SET_REAL_IP_FROM", "PROXY_TRUSTED"]

    defp on_orchestrator(module) do
      previous = Application.get_env(:homelab, :orchestrator)
      Application.put_env(:homelab, :orchestrator, module)
      on_exit(fn -> Application.put_env(:homelab, :orchestrator, previous) end)
    end

    # No other container of the app's space is in it, and Traefik is.
    test "says to trust the half of HIAB's range that Traefik reaches apps from" do
      on_orchestrator(Homelab.Orchestrators.DockerEngine)

      assert InfraDetector.resolve_proxy(@trust, %{}, "") ==
               Map.new(@trust, &{&1, "172.16.0.0/17"})

      on_exit(fn -> Homelab.Settings.evict(NetworkRange.setting()) end)
      {:ok, _} = Homelab.Settings.set(NetworkRange.setting(), "10.60.0.0/20")

      assert InfraDetector.resolve_proxy(@trust, %{}, "") ==
               Map.new(@trust, &{&1, "10.60.0.0/21"})
    end

    for saved <- ["", "garbage", "172.16.0.0", "8.8.0.0/16"] do
      test "says no address while #{inspect(saved)} is saved as HIAB's range" do
        on_orchestrator(Homelab.Orchestrators.DockerEngine)
        on_exit(fn -> Homelab.Settings.evict(NetworkRange.setting()) end)
        {:ok, _} = Homelab.Settings.set(NetworkRange.setting(), unquote(saved))

        assert InfraDetector.resolve_proxy(@trust, %{}, "") == %{}
      end
    end

    test "says no address while the network of a space is in the half for apps" do
      on_orchestrator(Homelab.Orchestrators.DockerEngine)
      Process.put(:docker_client, Homelab.Mocks.DockerClient)

      Mox.stub(Homelab.Mocks.DockerClient, :get, fn "/networks", _opts ->
        config = [%{"Subnet" => "172.16.2.0/24"}]
        {:ok, [%{"Name" => "homelab_tenant_old", "IPAM" => %{"Config" => config}}]}
      end)

      assert InfraDetector.resolve_proxy(@trust, %{}, "") == %{}
    end

    test "says private ranges on Docker Swarm, where Docker chooses the addresses" do
      on_orchestrator(Homelab.Orchestrators.DockerSwarm)
      result = InfraDetector.resolve_proxy(@trust, %{}, "")
      assert result["TRUSTED_PROXIES"] == "172.16.0.0/12,10.0.0.0/8,192.168.0.0/16"
      assert result["SET_REAL_IP_FROM"] == "172.16.0.0/12"
    end

    test "says no address while Docker cannot be asked which kind of network an app gets" do
      on_orchestrator(nil)
      Process.put(:docker_client, Homelab.Mocks.DockerClient)
      Mox.stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, :timeout} end)

      assert InfraDetector.resolve_proxy(["FORWARDED_FOR" | @trust], %{}, "") ==
               %{"FORWARDED_FOR" => "X-Forwarded-For"}
    end

    test "suggests header for FORWARDED vars" do
      result = InfraDetector.resolve_proxy(["FORWARDED_FOR"], %{}, "")
      assert result["FORWARDED_FOR"] == "X-Forwarded-For"
    end

    test "handles multiple keys" do
      result = InfraDetector.resolve_proxy(["TRUSTED_PROXIES", "FORWARDED_FOR"], %{}, "")
      assert map_size(result) == 2
    end
  end

  describe "resolve_app_url/3" do
    test "uses provided domain" do
      result = InfraDetector.resolve_app_url(["APP_URL"], %{}, "myapp.example.com")
      assert result["APP_URL"] == "https://myapp.example.com"
    end

    test "falls back to homelab.local without domain" do
      result = InfraDetector.resolve_app_url(["APP_URL"], %{}, "")
      assert result["APP_URL"] == "https://app.homelab.local"
    end

    test "strips https:// for DOMAIN keys" do
      result = InfraDetector.resolve_app_url(["APP_DOMAIN"], %{}, "myapp.example.com")
      assert result["APP_DOMAIN"] == "myapp.example.com"
    end

    test "strips https:// for HOSTNAME keys" do
      result = InfraDetector.resolve_app_url(["HOSTNAME"], %{}, "myapp.example.com")
      assert result["HOSTNAME"] == "myapp.example.com"
    end

    test "uses full URL for generic keys" do
      result = InfraDetector.resolve_app_url(["SITE_URL"], %{}, "myapp.example.com")
      assert result["SITE_URL"] == "https://myapp.example.com"
    end

    test "handles nil domain" do
      result = InfraDetector.resolve_app_url(["APP_URL"], %{}, nil)
      assert result["APP_URL"] == "https://app.homelab.local"
    end
  end

  describe "resolve_mail/3" do
    test "suggests port 587 for PORT keys" do
      result = InfraDetector.resolve_mail(["MAIL_PORT"], %{}, "")
      assert result["MAIL_PORT"] == "587"
    end

    test "suggests tls for ENCRYPTION keys" do
      result = InfraDetector.resolve_mail(["MAIL_ENCRYPTION"], %{}, "")
      assert result["MAIL_ENCRYPTION"] == "tls"
    end

    test "suggests noreply address for FROM keys" do
      result = InfraDetector.resolve_mail(["MAIL_FROM"], %{}, "")
      assert result["MAIL_FROM"] == "noreply@homelab.local"
    end

    test "suggests tls for SECURE keys" do
      result = InfraDetector.resolve_mail(["SMTP_SECURE"], %{}, "")
      assert result["SMTP_SECURE"] == "tls"
    end

    test "filters out empty host suggestions" do
      result = InfraDetector.resolve_mail(["SMTP_HOST"], %{}, "")
      refute Map.has_key?(result, "SMTP_HOST")
    end
  end
end
