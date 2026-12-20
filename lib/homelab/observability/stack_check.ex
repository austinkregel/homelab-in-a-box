defmodule Homelab.Observability.StackCheck do
  @moduledoc """
  Whether HIAB can use the apps somebody else set up, asked of the apps themselves before
  they are linked.

  Each store is sent an empty OTLP request where HIAB will send its signals: only the right
  app takes one there, and it stores nothing. The apps publish no ports, so HIAB joins their
  network to ask.
  """

  alias Homelab.Deployments.{Deployment, SpecBuilder}
  alias Homelab.Observability.{StackHttp, StackRoles}
  alias Homelab.SelfContainer

  @doc """
  Asks each app of `used`, by role. `roles` are all the roles in the stack: some versions
  only matter beside another app.

  HIAB stays on the network when every app will do, and goes back to where it was when not.
  Returns `{:ok, joined?}`, with whether HIAB was put on the network for this, or
  `{:error, {:apps_refused, reasons}}` with a sentence for each app that will not do.
  """
  @spec run(Homelab.Tenants.Tenant.t(), %{atom() => Deployment.t()}, [atom()]) ::
          {:ok, boolean()} | {:error, term()}
  def run(_tenant, used, _roles) when map_size(used) == 0, do: {:ok, false}

  def run(tenant, used, roles) do
    network = SpecBuilder.tenant_network(tenant)

    with {:ok, on_it?} <- SelfContainer.on?(network),
         :ok <- SelfContainer.join(network) do
      used
      |> Enum.flat_map(fn {role, deployment} -> refusals(role, deployment, tenant, roles) end)
      |> settle(network, on_it?)
    end
  end

  defp settle([], _network, on_it?), do: {:ok, not on_it?}

  defp settle(reasons, network, on_it?) do
    with :ok <- if(on_it?, do: :ok, else: SelfContainer.leave(network)),
         do: {:error, {:apps_refused, reasons}}
  end

  defp refusals(role, deployment, tenant, roles) do
    host = SpecBuilder.service_name(tenant, deployment.app_template)

    case check(role, host, roles) do
      :ok -> []
      {:error, reason} -> [reason]
    end
  end

  defp check(role, host, roles) when role in [:traces, :metrics, :logs] do
    {^role, path} = StackRoles.ingest(role)

    with {:ok, _} <- StackHttp.post(host, role, path, "", "application/x-protobuf"),
         do: if(role == :logs and :dashboards in roles, do: version(role, host), else: :ok)
  end

  defp check(:alerts, host, _roles) do
    with {:ok, _} <- StackHttp.get(host, :alerts, "/-/healthy"), do: :ok
  end

  defp check(:dashboards, host, _roles), do: version(:dashboards, host)

  defp version(role, host) do
    with {:ok, version} <- read_version(role, host), do: new_enough(role, version)
  end

  defp new_enough(role, version) do
    {requirement, words} = StackRoles.version_needed(role)
    name = StackRoles.template(role).name

    case Version.parse(version) do
      {:ok, parsed} ->
        if Version.match?(parsed, requirement),
          do: :ok,
          else: {:error, "#{name} is #{version}, and HIAB's Grafana data sources need #{words}"}

      :error ->
        {:error, "#{name} did not say which version it is"}
    end
  end

  defp read_version(:dashboards, host) do
    with {:ok, body} <- StackHttp.get(host, :dashboards, "/api/health") do
      case Jason.decode(body) do
        {:ok, %{"version" => version}} when is_binary(version) -> {:ok, version}
        _ -> {:ok, ""}
      end
    end
  end

  # VictoriaLogs names its release in its own metrics.
  defp read_version(:logs, host) do
    with {:ok, body} <- StackHttp.get(host, :logs, "/metrics") do
      case Regex.run(~r/^vm_app_version\{[^}]*short_version="v?([^"]*)"/m, body) do
        [_, version] -> {:ok, version}
        nil -> {:ok, ""}
      end
    end
  end
end
