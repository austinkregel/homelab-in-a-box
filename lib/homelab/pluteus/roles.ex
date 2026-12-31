defmodule Homelab.Pluteus.Roles do
  @moduledoc """
  The four apps of a Pluteus install: what each one runs, and what it is given.

  `template/1` is what every install shares. `deployment/2`, `env/2` and `secrets/2` depend
  on the install, described by a `t:context/0`.
  """

  @behaviour Homelab.CuratedStack

  alias Homelab.Deployments.SpecBuilder

  @roles [:db, :work_db, :sidecar, :app]

  # The app and the sidecar are released together.
  @version "v0.1.0"

  @postgres_data "/var/lib/postgresql/data"
  @storage "/data/storage"
  @corpora "/data/corpora"

  @typedoc """
    * `hosts` - the name each role answers to on the space's network
    * `storage_volume` - the volume the app keeps its files in, which the sidecar reads
    * `domain` - the address Pluteus is opened at
    * `oidc_issuer`, `oidc_client_id`, `oidc_client_secret` - its client at the identity
      provider
    * `folders` - the host folders to read, each with a `name`, a `host_path` and the `days`
      between full checks
    * `generated` - the passwords and keys made for the install
  """
  @type context :: %{
          hosts: %{atom() => String.t()},
          storage_volume: String.t(),
          domain: String.t(),
          oidc_issuer: String.t(),
          oidc_client_id: String.t(),
          oidc_client_secret: String.t(),
          folders: [%{name: String.t(), host_path: String.t(), days: pos_integer()}],
          generated: %{atom() => String.t()}
        }

  @impl true
  def name, do: "Pluteus"

  @impl true
  def all, do: @roles

  @impl true
  def source, do: "pluteus"

  @impl true
  def context(opts, space, templates) do
    Map.merge(opts, %{
      hosts: Map.new(templates, fn {role, t} -> {role, SpecBuilder.service_name(space, t)} end),
      storage_volume: SpecBuilder.volume_name(space.slug, templates.app.slug, @storage),
      generated: generate()
    })
  end

  @impl true
  def template(role) do
    {slug, name, image, version, description} = app(role)

    %{
      slug: slug,
      name: name,
      image: "#{image}:#{version}",
      version: version,
      description: description,
      category: "media",
      source: source(),
      source_id: to_string(role),
      # Pluteus signs people in itself, and music apps cannot follow a sign-in page put in
      # front of it.
      exposure_mode: if(role == :app, do: :public, else: :service),
      auth_integration: false,
      auth_mode: :none,
      image_origin: :registry,
      ports: [
        %{
          "internal" => port(role),
          "role" => if(role in [:db, :work_db], do: "database", else: "web"),
          "published" => false
        }
      ],
      volumes: Enum.map(volumes(role), &%{"container_path" => &1, "type" => "volume"}),
      resource_limits: %{
        "memory_mb" => if(role in [:db, :work_db], do: 1024, else: 2048),
        "cpu_shares" => 1000
      },
      health_check: %{
        "command" => health_command(role),
        "interval" => 10,
        "timeout" => 5,
        "retries" => 5,
        "start_period" => if(role == :app, do: 120, else: 60)
      }
    }
  end

  # Pluteus needs pgvector, which the plain Postgres image does not have.
  defp app(:db),
    do:
      {"pluteus-db", "Pluteus catalogue database", "pgvector/pgvector", "pg17",
       "Pluteus's catalogue"}

  defp app(:work_db),
    do:
      {"pluteus-work-db", "Pluteus work database", "pgvector/pgvector", "pg17",
       "Pluteus's job queue and downloaded reference data"}

  defp app(:sidecar),
    do:
      {"pluteus-sidecar", "Pluteus analysis", "ghcr.io/austinkregel/pluteus-media-sidecar",
       @version, "Analyses audio for Pluteus"}

  defp app(:app),
    do:
      {"pluteus", "Pluteus", "ghcr.io/austinkregel/pluteus-media", @version,
       "Household media library for music, film, television, books and photographs"}

  @doc "The port a role listens on."
  def port(role) when role in [:db, :work_db], do: 5432
  def port(:sidecar), do: 8000
  def port(:app), do: 4000

  defp volumes(role) when role in [:db, :work_db], do: [@postgres_data]
  defp volumes(:sidecar), do: []
  defp volumes(:app), do: [@storage, "/data/inbox", @corpora]

  defp health_command(role) when role in [:db, :work_db],
    do: "pg_isready -U postgres -h 127.0.0.1"

  defp health_command(:sidecar) do
    ~s|python -c "import urllib.request; | <>
      ~s|urllib.request.urlopen('http://127.0.0.1:8000/describe')"|
  end

  defp health_command(:app),
    do: "curl -fsS http://127.0.0.1:4000/auth/signed-out > /dev/null"

  # Made once for an install. The database passwords go in URLs, so they are hex.
  defp generate do
    %{
      db_password: hex(24),
      work_db_password: hex(24),
      secret_key_base: hex(48),
      # Pluteus takes exactly 32 bytes in padded base64.
      app_password_key: Base.encode64(:crypto.strong_rand_bytes(32))
    }
  end

  defp hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @impl true
  def deployment(role, context) do
    # Pluteus exits when its database stops, as it does for a backup, and has to come back.
    role
    |> settings(context)
    |> Map.put(:restart_policy_override, "unless-stopped")
  end

  defp settings(role, _context) when role in [:db, :work_db], do: %{}

  defp settings(:sidecar, %{folders: folders} = context) do
    storage = %{
      "container_path" => @storage,
      "type" => "volume",
      "source" => context.storage_volume,
      "read_only" => true,
      "borrowed" => true
    }

    %{volumes_override: [storage | Enum.map(folders, &mount/1)]}
  end

  defp settings(:app, %{folders: folders} = context) do
    %{
      domain: context.domain,
      volumes_override: template(:app).volumes ++ Enum.map(folders, &mount/1)
    }
  end

  @impl true
  def env(role, _context) when role in [:db, :work_db], do: %{}

  def env(:sidecar, %{folders: folders}),
    do: %{"ALLOWED_ROOTS" => Enum.join([@storage | Enum.map(folders, &folder_path/1)], ":")}

  def env(:app, %{folders: folders, hosts: hosts} = context) do
    env = %{
      "PHX_HOST" => context.domain,
      "SIDECAR_URL" => "http://#{hosts.sidecar}:#{port(:sidecar)}",
      "OIDC_ISSUER" => context.oidc_issuer,
      "OIDC_CLIENT_ID" => context.oidc_client_id
    }

    if folders == [], do: env, else: Map.put(env, "LIBRARY_ROOTS", roots(folders))
  end

  defp roots(folders),
    do: Enum.map_join(folders, ";", &"#{&1.name}:#{folder_path(&1)}:#{&1.days}")

  defp mount(folder) do
    %{
      "container_path" => folder_path(folder),
      "type" => "bind",
      "source" => folder.host_path,
      "read_only" => true
    }
  end

  defp folder_path(%{name: name}), do: "/library/#{name}"

  @impl true
  def secrets(:db, %{generated: generated}), do: %{"POSTGRES_PASSWORD" => generated.db_password}

  def secrets(:work_db, %{generated: generated}),
    do: %{"POSTGRES_PASSWORD" => generated.work_db_password}

  def secrets(:sidecar, _context), do: %{}

  def secrets(:app, %{generated: generated, hosts: hosts} = context) do
    work_db = "ecto://postgres:#{generated.work_db_password}@#{hosts.work_db}"

    %{
      "DATABASE_URL" => "ecto://postgres:#{generated.db_password}@#{hosts.db}/pluteus",
      "JOBS_DATABASE_URL" => "#{work_db}/pluteus_jobs",
      "CORPUS_DATABASE_URL" => "#{work_db}/pluteus_corpora",
      "SECRET_KEY_BASE" => generated.secret_key_base,
      "APP_PASSWORD_KEY" => generated.app_password_key,
      "OIDC_CLIENT_SECRET" => context.oidc_client_secret
    }
  end

  # What can be downloaded again, and the operator's own folders. A borrowed volume is left
  # out by itself.
  @impl true
  def not_backed_up(:db, _context), do: []
  def not_backed_up(:work_db, _context), do: [@postgres_data]
  def not_backed_up(:sidecar, %{folders: folders}), do: Enum.map(folders, &folder_path/1)

  def not_backed_up(:app, %{folders: folders}),
    do: [@corpora | Enum.map(folders, &folder_path/1)]
end
