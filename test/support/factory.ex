defmodule Homelab.Factory do
  use ExMachina.Ecto, repo: Homelab.Repo

  alias Homelab.Crypto
  alias Homelab.Deployments.{Environment, EnvVar, SpecBuilder}
  alias Homelab.SecretKeys

  def user_factory do
    %Homelab.Accounts.User{
      sub: sequence(:sub, &"oidc-sub-#{&1}"),
      email: sequence(:email, &"user#{&1}@test.local"),
      name: sequence(:name, &"User #{&1}"),
      role: :admin
    }
  end

  def tenant_factory do
    %Homelab.Tenants.Tenant{
      name: sequence(:name, &"Tenant #{&1}"),
      slug: sequence(:slug, &"tenant-#{&1}"),
      status: :active,
      settings: %{}
    }
  end

  def app_template_factory do
    %Homelab.Catalog.AppTemplate{
      slug: sequence(:slug, &"app-#{&1}"),
      name: sequence(:name, &"App #{&1}"),
      description: "A test application",
      version: "1.0.0",
      image: "testapp:latest",
      exposure_mode: :sso_protected,
      auth_integration: true,
      default_env: %{"APP_ENV" => "production"},
      required_env: [],
      volumes: [%{"container_path" => "/data"}],
      ports: [%{"container" => 8080, "protocol" => "tcp"}],
      resource_limits: %{"memory_mb" => 256, "cpu_shares" => 512},
      backup_policy: %{"enabled" => true, "schedule" => "0 2 * * *", "paths" => ["/data"]},
      health_check: %{"path" => "/health", "interval" => 30},
      depends_on: []
    }
  end

  def deployment_factory do
    %Homelab.Deployments.Deployment{
      status: :pending,
      external_id: nil,
      domain: sequence(:domain, &"app-#{&1}.tenant.homelab.local"),
      computed_spec: nil,
      tenant: build(:tenant),
      app_template: build(:app_template)
    }
  end

  @doc """
  Variables for `env_vars` of a deployment. Each is marked secret when its name suggests a
  credential, unless `secret:` in `opts` says; `origin:` is `:operator` by default.
  """
  def env_vars(values, opts \\ []) do
    for {key, value} <- values do
      %EnvVar{
        key: key,
        value: Crypto.encrypt(value),
        origin: Keyword.get(opts, :origin, :operator),
        secret: Keyword.get_lazy(opts, :secret, fn -> SecretKeys.sensitive?(key) end)
      }
    end
  end

  @doc "The variables a deployment, or the one with an id, has now, decrypted."
  def env_of(%{id: id}), do: env_of(id)

  def env_of(id) do
    {:ok, values} = Environment.values(id)
    values
  end

  def domain_factory do
    %Homelab.Networking.Domain{
      fqdn: sequence(:fqdn, &"app-#{&1}.tenant.homelab.local"),
      exposure_mode: :sso_protected,
      tls_status: :pending,
      tls_expires_at: nil,
      # Never observed, which is what a freshly created row is. Tests that care about a
      # recorded observation set these explicitly.
      tls_observed_status: nil,
      tls_matched_name: nil,
      tls_issuer: nil,
      tls_checked_at: nil,
      deployment: build(:deployment)
    }
  end

  def dns_zone_factory do
    %Homelab.Networking.DnsZone{
      name: sequence(:zone_name, &"zone-#{&1}.example.com"),
      provider: "manual",
      provider_zone_id: nil,
      sync_status: :pending,
      last_synced_at: nil
    }
  end

  def dns_record_factory do
    %Homelab.Networking.DnsRecord{
      name: sequence(:record_name, &"host-#{&1}"),
      type: "A",
      value: "192.168.1.10",
      ttl: 300,
      scope: :public,
      managed: true,
      provider_record_id: nil,
      dns_zone: build(:dns_zone)
    }
  end

  def backup_job_factory do
    %Homelab.Backups.BackupJob{
      status: :pending,
      scheduled_at: DateTime.utc_now() |> DateTime.truncate(:second),
      started_at: nil,
      completed_at: nil,
      snapshot_id: nil,
      size_bytes: nil,
      error_message: nil,
      archive_state: :present,
      deployment: build(:deployment)
    }
  end

  @doc """
  The part of a backup's manifest that says which mounts it holds: every one the settings
  of `deployment` have, or those at `paths`. A backup without it cannot be restored.
  """
  def backup_manifest(deployment, paths \\ nil) do
    volumes =
      deployment
      |> Homelab.Repo.preload([:tenant, :app_template])
      |> SpecBuilder.volumes()
      |> Enum.filter(&(is_nil(paths) or &1.target in paths))

    %{
      "mounts" =>
        for {volume, index} <- Enum.with_index(volumes) do
          %{
            "index" => index,
            "path" => volume.target,
            "kind" => "dir",
            "type" => volume.type,
            "source" => volume.source,
            "filesystem" => "ext4",
            "entries" => 1
          }
        end
    }
  end

  def notification_factory do
    %Homelab.Notifications.Notification{
      title: sequence(:notif_title, &"Notification #{&1}"),
      body: "Something happened",
      severity: "info",
      read_at: nil,
      link: nil,
      user: build(:user)
    }
  end

  def service_status_factory do
    %{
      id: sequence(:id, &"svc_#{&1}"),
      name: sequence(:name, &"homelab_tenant_app_#{&1}"),
      state: :running,
      health: :none,
      replicas: 1,
      image: "testapp:latest",
      labels: %{
        "homelab.managed" => "true",
        "homelab.tenant" => "test-tenant",
        "homelab.app" => "test-app"
      }
    }
  end
end
