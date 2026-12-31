defmodule Homelab.Stalwart.Roles do
  @moduledoc """
  The one app of a Stalwart install: a mail, calendar and contacts server for the network it
  is on. `Homelab.Stalwart.Plan` has its settings, which it keeps in its own database.
  """

  @behaviour Homelab.CuratedStack

  alias Homelab.Backups
  alias Homelab.Deployments.StackRows
  alias Homelab.Stalwart.{Password, Server}

  @version "v1.3.1"
  @http 8080
  @config "/etc/stalwart"
  @data "/var/lib/stalwart"
  @certificate "/etc/stalwart-certificate"
  @backup_at ~T[03:00:00]

  @mail_ports [
    {25, "smtp", "SMTP"},
    {465, "submissions", "Submission"},
    {587, "submission", "Submission"},
    {993, "imaps", "IMAP"}
  ]

  @typedoc """
    * `host` - the address of its web admin, and the name mail apps connect to
    * `domain` - the domain it takes mail for
    * `inbox` - the name of the account that gets the mail no other account does
  """
  @type context :: %{host: String.t(), domain: String.t(), inbox: String.t()}

  @doc "The port of its web admin, JMAP, CalDAV and CardDAV."
  def http_port, do: @http

  @doc "The ports it takes on the host, as `{port, listener, label}`."
  def mail_ports, do: @mail_ports

  @doc "The version it runs."
  def version, do: String.trim_leading(@version, "v")

  @doc "The folder of its configuration file."
  def config_path, do: @config

  @doc "The folder of its database."
  def data_path, do: @data

  @doc "The folder of its certificate and key."
  def certificate_path, do: @certificate

  @doc "The user and group its image runs as."
  def owner, do: "2000:2000"

  @impl true
  def name, do: "Stalwart"

  @impl true
  def source, do: "stalwart"

  @impl true
  def all, do: [:server]

  @impl true
  def template(:server) do
    %{
      slug: "stalwart",
      name: "Stalwart",
      image: "ghcr.io/stalwartlabs/stalwart:#{@version}",
      version: @version,
      description: "Mail, calendars and contacts that stay inside your network",
      category: "communication",
      source: source(),
      source_id: "server",
      # Mail apps and calendar clients cannot follow a sign-in page put in front of it.
      exposure_mode: :private,
      auth_integration: false,
      auth_mode: :none,
      image_origin: :registry,
      ports: [
        %{"internal" => @http, "role" => "web", "published" => false}
        | for {port, listener, _label} <- @mail_ports do
            %{
              "internal" => port,
              "external" => port,
              "role" => listener,
              "published" => true
            }
          end
      ],
      volumes: [
        %{"container_path" => @config, "type" => "volume"},
        %{"container_path" => @data, "type" => "volume"},
        %{"container_path" => @certificate, "type" => "volume", "read_only" => true}
      ],
      resource_limits: %{"memory_mb" => 1024, "cpu_shares" => 1000},
      health_check: %{
        "test" => ["CMD", "curl", "-fsS", "http://127.0.0.1:#{@http}/healthz/live"],
        "interval" => 10,
        "timeout" => 5,
        "retries" => 3,
        "start_period" => 30
      }
    }
  end

  @impl true
  def context(opts, _space, _templates), do: opts

  @impl true
  def deployment(:server, context) do
    %{
      domain: context.host,
      internal_dns_only: true,
      restart_policy_override: "unless-stopped"
    }
  end

  @impl true
  def env(:server, _context), do: %{}

  @impl true
  def secrets(:server, _context), do: %{}

  # HIAB fills it again from what Traefik has.
  @impl true
  def not_backed_up(:server, _context), do: [@certificate]

  @impl true
  def created!(%{server: deployment}, context) do
    %Server{deployment_id: deployment.id}
    |> Server.changeset(%{domain: context.domain, inbox: context.inbox})
    |> StackRows.insert!()

    for account <- [context.inbox, Server.admin()],
        do: Password.create!(deployment.id, account)

    {:ok, _schedule} =
      Backups.put_schedule(deployment.id, %{enabled: true, time_of_day: @backup_at})

    :ok
  end

  @impl true
  def steps(_context) do
    [
      %{stage: :prepare, type: :set_up_mail_server, resource_handle: %{}},
      %{stage: :reachability, type: :copy_mail_certificate, resource_handle: %{}},
      %{stage: :reachability, type: :publish_mail_records, resource_handle: %{}}
    ]
  end
end
