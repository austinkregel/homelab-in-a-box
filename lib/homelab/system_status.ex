defmodule Homelab.SystemStatus do
  @moduledoc """
  Whether the control plane is ready, and what is wrong when it is not.

  Ready means all of these hold:

    * the database answers `SELECT 1`;
    * the Docker daemon answers `GET /_ping`;
    * the background services the plane depends on are running:
      `Homelab.Services.DockerEventListener`, `Homelab.Services.BackupScheduler` and
      `Homelab.Services.CertManager`.

  `check/0` runs the checks now. `GET /api/v1/health` reports its result, and
  `Homelab.Services.SystemStatusMonitor` runs it every 10 seconds, keeps the latest result
  for `current/0` and broadcasts each one on `topic/0`, which is what the sidebar shows.
  """

  alias Ecto.Adapters.SQL
  alias Homelab.Docker.Client, as: DockerClient

  @services [
    {Homelab.Services.DockerEventListener, "Docker event listener"},
    {Homelab.Services.BackupScheduler, "Backup scheduler"},
    {Homelab.Services.CertManager, "Certificate manager"}
  ]

  # A check that hangs must not hold up the next one for long. Docker's is the shorter:
  # a daemon answers its ping in milliseconds, and `GET /api/v1/health` runs this check
  # inside the container HEALTHCHECK's 5 s timeout.
  @timeout 5_000
  @docker_timeout 2_000

  @topic "system_status"
  @table :homelab_system_status

  @enforce_keys [:database, :docker, :services]
  defstruct [:database, :docker, :services]

  @type t :: %__MODULE__{
          database: :ok | :unavailable,
          docker: :ok | :unreachable,
          services: [{module(), String.t(), :running | :not_running}]
        }

  @doc "Runs every check now."
  @spec check() :: t()
  def check, do: %__MODULE__{database: database(), docker: docker(), services: services()}

  @doc "Whether the database answers a query."
  @spec database() :: :ok | :unavailable
  def database do
    case SQL.query(Homelab.Repo, "SELECT 1", [], timeout: @timeout) do
      {:ok, _} -> :ok
      {:error, _} -> :unavailable
    end
  end

  @doc "Whether the Docker daemon answers its ping endpoint."
  @spec docker() :: :ok | :unreachable
  def docker do
    case DockerClient.get("/_ping", receive_timeout: @docker_timeout) do
      {:ok, _} -> :ok
      {:error, _} -> :unreachable
    end
  end

  @doc "Each background service the plane depends on, with whether it is running."
  @spec services() :: [{module(), String.t(), :running | :not_running}]
  def services do
    for {module, label} <- @services do
      {module, label, if(GenServer.whereis(module), do: :running, else: :not_running)}
    end
  end

  @doc "What is wrong, one line per failed check; empty when the plane is ready."
  @spec problems(t()) :: [String.t()]
  def problems(%__MODULE__{} = status) do
    database = if status.database == :ok, do: [], else: ["Database unavailable"]
    docker = if status.docker == :ok, do: [], else: ["Docker unreachable"]

    services =
      for {_module, label, :not_running} <- status.services, do: "#{label} not running"

    database ++ docker ++ services
  end

  @doc "Whether every check passed."
  @spec ready?(t()) :: boolean()
  def ready?(%__MODULE__{} = status), do: problems(status) == []

  @doc "The PubSub topic each new result is broadcast on, as `{:system_status, t()}`."
  def topic, do: @topic

  @doc "The ETS table the monitor keeps the latest result in."
  def table, do: @table

  @doc """
  The monitor's latest result; `:checking` while it runs its first check; or
  `:monitor_not_running` when there is no monitor to ask (it is one of the background
  services, so it is not started where they are not).
  """
  @spec current() :: t() | :checking | :monitor_not_running
  def current do
    case :ets.lookup(@table, :status) do
      [{:status, status}] -> status
      [] -> :checking
    end
  rescue
    # The table belongs to the monitor and goes when it does.
    ArgumentError -> :monitor_not_running
  end
end
