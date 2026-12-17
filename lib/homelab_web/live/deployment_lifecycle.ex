defmodule HomelabWeb.DeploymentLifecycle do
  @moduledoc """
  Start, Stop and Restart of a deployment, run as a task of the page that asked.

  Each one waits on the orchestrator. Start pulls the image; Stop waits out the
  container's stop timeout; on Swarm, Start and Restart return only once Swarm has
  decided the update (stop-first, then the new task's health), which can be minutes.
  Run in the LiveView's own process, that wait froze the page: no clicks, no refresh,
  no live updates until it ended.

  So the call runs under `start_async/3`, keyed `{#{inspect(__MODULE__)}, deployment_id}`.
  `@lifecycle_pending` maps a deployment id to the action running for it, which the
  page renders as a disabled control naming the action, and `finish/3` turns the
  result into a flash. Start on a netns donor with containers in its namespace plans
  the stack's release instead of starting a container, and the flash says so.

  The task belongs to the page, as the call did when it ran in the page's process:
  closing the page mid-call ends it.
  """

  import Phoenix.Component, only: [assign: 3, update: 3]
  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3]

  alias Homelab.Deployments
  alias Homelab.Deployments.{Deployment, Release}

  @type action :: :start | :stop | :restart

  @actions [:start, :stop, :restart]

  @doc "Sets up `@lifecycle_pending` with nothing running."
  def init(socket), do: assign(socket, :lifecycle_pending, %{})

  @doc """
  Runs `action` on `deployment` as a task of this page.

  Refused with a flash while another action is still running for the same deployment:
  two orchestrator calls on one workload at once would race each other.
  """
  def run(socket, deployment, action) when action in @actions do
    name = deployment.app_template.name

    case Map.fetch(socket.assigns.lifecycle_pending, deployment.id) do
      {:ok, %{action: running}} ->
        put_flash(socket, :error, "#{name} is already #{progressive(running)}.")

      :error ->
        socket
        |> update(:lifecycle_pending, &Map.put(&1, deployment.id, %{action: action, name: name}))
        |> start_async({__MODULE__, deployment.id}, fn -> call(action, deployment) end)
    end
  end

  @doc """
  Ends the action behind `{#{inspect(__MODULE__)}, deployment_id}`: clears it from
  `@lifecycle_pending` and says how it went in a flash. A task that crashed is a
  failure with the crash as its reason.
  """
  def finish(socket, {__MODULE__, id}, result) do
    %{action: action, name: name} = Map.fetch!(socket.assigns.lifecycle_pending, id)
    socket = update(socket, :lifecycle_pending, &Map.delete(&1, id))

    case result do
      {:ok, {:ok, %Release{}}} ->
        put_flash(
          socket,
          :info,
          "#{name}: release started for the whole network group, watch the Releases tab."
        )

      {:ok, {:ok, %Deployment{}}} ->
        put_flash(socket, :info, done(action, name))

      {:ok, {:error, reason}} ->
        put_flash(socket, :error, "Failed to #{action} #{name}: #{describe(action, reason)}")

      {:exit, reason} ->
        put_flash(socket, :error, "Failed to #{action} #{name}: it crashed (#{inspect(reason)})")
    end
  end

  @doc "Whether an action is running for `deployment_id`."
  def busy?(lifecycle_pending, deployment_id), do: Map.has_key?(lifecycle_pending, deployment_id)

  @doc """
  What the control for `action` reads: `idle` normally, and the action in progress
  (\"Restarting…\") while it runs for `deployment_id`.
  """
  def label(lifecycle_pending, deployment_id, action, idle) do
    case Map.get(lifecycle_pending, deployment_id) do
      %{action: ^action} -> String.capitalize(progressive(action)) <> "…"
      _ -> idle
    end
  end

  defp call(:start, deployment), do: Deployments.start_deployment(deployment)
  defp call(:stop, deployment), do: Deployments.stop_deployment(deployment)
  defp call(:restart, deployment), do: Deployments.restart_deployment(deployment)

  defp progressive(:start), do: "starting"
  defp progressive(:stop), do: "stopping"
  defp progressive(:restart), do: "restarting"

  defp done(:start, name), do: "#{name} starting."
  defp done(:stop, name), do: "#{name} stopped."
  defp done(:restart, name), do: "#{name} restarted."

  defp describe(:restart, :not_deployed), do: "it has no container to restart"
  defp describe(_action, %Ecto.Changeset{} = changeset), do: inspect(changeset.errors)
  defp describe(_action, reason) when is_binary(reason), do: reason
  defp describe(_action, reason), do: inspect(reason)
end
