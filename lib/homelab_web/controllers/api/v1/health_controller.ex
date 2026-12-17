defmodule HomelabWeb.Api.V1.HealthController do
  use HomelabWeb, :controller

  alias Homelab.SystemStatus

  # Reports every check `Homelab.SystemStatus` makes, run now. The status code follows the
  # database alone: the container's HEALTHCHECK reads it, and a plane whose database
  # answers can still serve its UI and say what else is wrong.
  def index(conn, _params) do
    status = SystemStatus.check()

    health = %{
      status: "ok",
      version: Application.spec(:homelab, :vsn) |> to_string(),
      services:
        Map.merge(
          %{
            database: if(status.database == :ok, do: "ok", else: "unavailable"),
            docker: if(status.docker == :ok, do: "ok", else: "unreachable")
          },
          Map.new(status.services, fn {module, _label, state} ->
            {service_key(module), if(state == :running, do: "running", else: "not_running")}
          end)
        )
    }

    conn
    |> put_status(if status.database == :ok, do: 200, else: 503)
    |> json(health)
  end

  defp service_key(Homelab.Services.DockerEventListener), do: :docker_event_listener
  defp service_key(Homelab.Services.BackupScheduler), do: :backup_scheduler
  defp service_key(Homelab.Services.CertManager), do: :cert_manager
end
