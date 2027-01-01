defmodule Homelab.Observability.StackExport do
  @moduledoc """
  Starts HIAB's OpenTelemetry export to the observability stack, as a step of the boot.

  Which stack there is, is in the database, so this runs after `Homelab.MigrationRunner`.
  It does nothing when an `OTEL_EXPORTER_OTLP_*` variable is set: `Homelab.Application`
  has started that export already, and HIAB sends to one place.

  HIAB joins the stack's network first, since the stack's apps publish no ports. When it
  cannot, nothing is exported, and that is logged and told to every administrator. It
  does not stop the boot: HIAB is what the stack is repaired with.
  """

  require Logger

  alias Homelab.{Accounts, Notifications, Observability, SelfContainer}
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Docker.Network
  alias Homelab.Observability.{Stack, StackRoles, Stacks}
  alias Homelab.Services.ActivityLog

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :temporary
    }
  end

  def start_link(_opts) do
    unless Observability.enabled?(Observability.current()), do: start_export(Stacks.get())
    :ignore
  end

  defp start_export(%Stack{enabled: true} = stack) do
    network = SpecBuilder.tenant_network(stack.tenant)

    with :ok <- Network.ensure_for_workload(network),
         :ok <- SelfContainer.join(network) do
      endpoints = Stacks.endpoints(stack)

      for {signal, nil} <- endpoints do
        log("HIAB does not send its #{signal}: the app that stores them was deleted.")
      end

      Observability.start(endpoints)
    else
      {:error, reason} ->
        Application.put_env(:homelab, __MODULE__, failure: describe(reason))
        report("HIAB is not sending its traces, metrics and logs: #{describe(reason)}")
    end
  end

  defp start_export(_none_or_disabled), do: :ok

  @doc "Why the export to the stack was not started when HIAB was, or nil."
  @spec failure() :: String.t() | nil
  def failure, do: Application.get_env(:homelab, __MODULE__, [])[:failure]

  @doc """
  Brings the stack's configuration up to date, and reports what could not be. Run by a
  service of its own, because it starts containers and can restart apps.
  """
  def refresh_config do
    with {:error, failures} <- Stacks.refresh_config() do
      Enum.each(failures, fn {member, reason} -> config_failed(member, reason) end)
    end
  end

  # Deleting an app of the stack was somebody's choice, so it is logged and not announced.
  defp config_failed(member, {:apps_deleted, roles}) do
    log(
      "#{name(member)} keeps its configuration, which reads from apps that were deleted: " <>
        Enum.map_join(roles, ", ", &StackRoles.template(&1).name)
    )
  end

  defp config_failed(member, reason) do
    report("The configuration of #{name(member)} could not be updated: #{describe(reason)}")
  end

  defp name(%{deployment: deployment}), do: deployment.app_template.name

  defp log(message) do
    Logger.error("Observability stack: #{message}")
    ActivityLog.error("observability", message)
    :ok
  end

  defp report(message) do
    log(message)

    for user <- Accounts.list_admins() do
      {:ok, _} =
        Notifications.create(%{
          user_id: user.id,
          title: "Observability stack needs attention",
          body: message,
          severity: "error",
          link: "/settings?section=observability"
        })
    end

    :ok
  end

  defp describe(:not_in_a_container),
    do: "it does not run in a container, so it cannot join the stack's network."

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
