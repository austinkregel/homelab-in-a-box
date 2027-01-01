defmodule Homelab.Authentik.Roles do
  @moduledoc """
  The three apps of an Authentik install: what each one runs, and what it is given.

  The worker starts before the server, on an empty database, and is the only one with the
  variables Authentik makes its first administrator and API token from.
  `Homelab.Authentik.SetUp` takes them out again.
  """

  @behaviour Homelab.CuratedStack

  alias Homelab.Authentik.SetUp
  alias Homelab.Deployments.SpecBuilder

  @roles [:db, :worker, :server]

  @version "2026.11.1"
  @image "ghcr.io/goauthentik/server"

  @postgres_data "/var/lib/postgresql/data"

  # The image has a link at /data/media to /media.
  @files ["/data", "/media"]

  @first_email "AUTHENTIK_BOOTSTRAP_EMAIL"
  @first_password "AUTHENTIK_BOOTSTRAP_PASSWORD"
  @first_token "AUTHENTIK_BOOTSTRAP_TOKEN"

  @typedoc """
    * `hosts` - the name each role answers to on the space's network
    * `file_volumes` - the volume of each path Authentik keeps files at
    * `domain` - the address Authentik is opened at
    * `email` - the address of its first administrator
    * `generated` - the passwords and keys made for the install
  """
  @type context :: %{
          hosts: %{atom() => String.t()},
          file_volumes: %{String.t() => String.t()},
          domain: String.t(),
          email: String.t(),
          generated: %{atom() => String.t()}
        }

  @doc "The variables Authentik makes its first administrator and API token from."
  def first_variables,
    do: %{email: @first_email, password: @first_password, token: @first_token}

  @doc "What Authentik calls its first administrator."
  def first_admin, do: "akadmin"

  @doc "The release of Authentik that is installed."
  def version, do: @version

  @impl true
  def name, do: "Authentik"

  @impl true
  def all, do: @roles

  @impl true
  def source, do: "authentik"

  @impl true
  def context(opts, space, templates) do
    server = templates.server.slug

    Map.merge(opts, %{
      hosts: Map.new(templates, fn {role, t} -> {role, SpecBuilder.service_name(space, t)} end),
      file_volumes: Map.new(@files, &{&1, SpecBuilder.volume_name(space.slug, server, &1)}),
      generated: %{
        db_password: hex(24),
        secret_key: hex(32),
        first_password: hex(12),
        first_token: hex(32)
      }
    })
  end

  defp hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @impl true
  def release(apps), do: SetUp.release(apps)

  @impl true
  def template(role) do
    {slug, name, image, version, description} = app(role)

    %{
      slug: slug,
      name: name,
      image: "#{image}:#{version}",
      version: version,
      description: description,
      category: "security",
      source: source(),
      source_id: to_string(role),
      exposure_mode: if(role == :server, do: :public, else: :service),
      auth_integration: false,
      auth_mode: :none,
      image_origin: :registry,
      command: if(role == :db, do: nil, else: [to_string(role)]),
      ports: ports(role),
      volumes: Enum.map(volumes(role), &%{"container_path" => &1, "type" => "volume"}),
      resource_limits: %{
        "memory_mb" => if(role == :db, do: 1024, else: 2048),
        "cpu_shares" => 1000
      },
      health_check: %{
        "command" =>
          if(role == :db, do: "pg_isready -U authentik -h 127.0.0.1", else: "ak healthcheck"),
        "interval" => 10,
        "timeout" => 10,
        "retries" => 5,
        "start_period" => 120
      }
    }
  end

  defp app(:db),
    do: {"authentik-db", "Authentik database", "postgres", "17-alpine", "Authentik's database"}

  defp app(:worker),
    do:
      {"authentik-worker", "Authentik worker", @image, @version,
       "Runs Authentik's background work"}

  defp app(:server),
    do:
      {"authentik", "Authentik", @image, @version,
       "Sign-in for apps, over OpenID Connect and forward auth"}

  defp ports(:db), do: [%{"internal" => 5432, "role" => "database", "published" => false}]
  defp ports(:worker), do: []
  defp ports(:server), do: [%{"internal" => 9000, "role" => "web", "published" => false}]

  defp volumes(:db), do: [@postgres_data]
  defp volumes(:worker), do: []
  defp volumes(:server), do: @files

  @impl true
  def deployment(role, context),
    do: role |> settings(context) |> Map.put(:restart_policy_override, "unless-stopped")

  defp settings(:db, _context), do: %{}

  defp settings(:worker, %{file_volumes: volumes}) do
    %{
      volumes_override:
        for {path, volume} <- volumes do
          %{"container_path" => path, "type" => "volume", "source" => volume, "borrowed" => true}
        end
    }
  end

  defp settings(:server, %{domain: domain}), do: %{domain: domain}

  @impl true
  # The image calls the database after the user.
  def env(:db, _context), do: %{"POSTGRES_USER" => "authentik"}
  def env(:worker, context), do: Map.put(shared(context), @first_email, context.email)
  def env(:server, context), do: shared(context)

  defp shared(%{hosts: hosts, domain: domain}) do
    %{
      "AUTHENTIK_POSTGRESQL__HOST" => hosts.db,
      "AUTHENTIK_WEB__BASE_URL" => "https://#{domain}",
      "AUTHENTIK_DISABLE_UPDATE_CHECK" => "true",
      "AUTHENTIK_DISABLE_STARTUP_ANALYTICS" => "true",
      "AUTHENTIK_ERROR_REPORTING__ENABLED" => "false"
    }
  end

  @impl true
  def secrets(:db, %{generated: generated}), do: %{"POSTGRES_PASSWORD" => generated.db_password}

  def secrets(:worker, %{generated: generated} = context) do
    :server
    |> secrets(context)
    |> Map.merge(%{
      @first_password => generated.first_password,
      @first_token => generated.first_token
    })
  end

  def secrets(:server, %{generated: generated}) do
    %{
      "AUTHENTIK_POSTGRESQL__PASSWORD" => generated.db_password,
      "AUTHENTIK_SECRET_KEY" => generated.secret_key
    }
  end

  @impl true
  def not_backed_up(_role, _context), do: []
end
