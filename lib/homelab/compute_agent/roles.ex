defmodule Homelab.ComputeAgent.Roles do
  @moduledoc """
  The one app of a compute-agent-server install: what it runs, and what it is given.

  `template/1` is what every install shares. `deployment/2` and `secrets/2` depend on the
  install, described by a `t:context/0`.
  """

  @behaviour Homelab.CuratedStack

  alias Homelab.Catalog.Enrichers.DatabaseDetector

  @version "v0.4.1"
  @port 8443
  @data "/app/data"
  @certs "/app/certs"

  @typedoc """
    * `domain` - the address the dashboard is opened at and the agents connect to
    * `oidc_issuer`, `oidc_client_id`, `oidc_client_secret` - its client at the identity
      provider
    * `admin_permission` - the permission at that client that makes someone an administrator
    * `agent_token` - what the agents prove themselves with
  """
  @type context :: %{
          domain: String.t(),
          oidc_issuer: String.t(),
          oidc_client_id: String.t(),
          oidc_client_secret: String.t(),
          admin_permission: String.t(),
          agent_token: String.t()
        }

  @impl true
  def name, do: "compute-agent-server"

  @impl true
  def source, do: "compute-agent"

  @impl true
  def all, do: [:server]

  @impl true
  def template(:server) do
    %{
      slug: "compute-agent-server",
      name: "compute-agent-server",
      image: "ghcr.io/austinkregel/compute-agent-server:#{@version}",
      version: @version,
      description: "Dashboard and control plane for machines that run compute-agent",
      category: "monitoring",
      source: source(),
      source_id: "server",
      # It signs people in itself, and agents cannot follow a sign-in page put in front of it.
      exposure_mode: :public,
      auth_integration: false,
      auth_mode: :none,
      image_origin: :registry,
      ports: [%{"internal" => @port, "role" => "web", "published" => false}],
      volumes: [
        %{"container_path" => @data, "type" => "volume"},
        %{"container_path" => @certs, "type" => "volume"}
      ],
      resource_limits: %{"memory_mb" => 512, "cpu_shares" => 1000},
      # The image has no shell. The start period covers the five minutes that the server
      # keeps asking an identity provider that does not answer yet.
      health_check: %{
        "test" => ["CMD", "/app/compute-agent-server", "--healthcheck"],
        "interval" => 10,
        "timeout" => 5,
        "retries" => 3,
        "start_period" => 330
      }
    }
  end

  @impl true
  def context(opts, _space, _templates),
    do: %{opts | agent_token: opts.agent_token || DatabaseDetector.generate_secret()}

  @impl true
  def deployment(:server, context) do
    address = "https://#{context.domain}"

    %{
      domain: context.domain,
      restart_policy_override: "unless-stopped",
      env_overrides: %{
        "PORT" => to_string(@port),
        "SERVER_URL" => address,
        # Not one of `secrets/2`: whoever sets an agent up has to read it.
        "AUTH_TOKEN" => context.agent_token,
        "OIDC_ENABLED" => "true",
        "OIDC_ISSUER" => context.oidc_issuer,
        "OIDC_CLIENT_ID" => context.oidc_client_id,
        "OIDC_BASE_URL" => address,
        "OIDC_REDIRECT_URI" => address <> callback_path(),
        "OIDC_SCOPES" => "openid profile email",
        "OIDC_PERMISSIONS_ENDPOINT" =>
          String.trim_trailing(context.oidc_issuer, "/") <> "/api/client-permissions",
        "OIDC_ADMIN_PERMISSION" => context.admin_permission,
        "OIDC_REQUIRE_ENTITLEMENT" => "true",
        # Beside the database, which is on the volume already.
        "AUDIT_LOG_FILE" => "#{@data}/audit.jsonl",
        "EXEC_ALLOWLIST_STATE_PATH" => "#{@data}/exec-allowlist.json",
        "LOG_FILE" => "#{@data}/server.log"
      }
    }
  end

  @doc "Where the identity provider sends people back to."
  def callback_path, do: "/auth/callback"

  @impl true
  def secrets(:server, context), do: %{"OIDC_CLIENT_SECRET" => context.oidc_client_secret}

  # Traefik has the certificate, so this one stays empty.
  @impl true
  def not_backed_up(:server, _context), do: [@certs]
end
