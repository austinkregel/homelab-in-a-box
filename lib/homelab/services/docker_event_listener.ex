defmodule Homelab.Services.DockerEventListener do
  @moduledoc """
  Streams real-time container lifecycle events from the Docker daemon
  and updates deployment status accordingly.

  Provides the fast, event-driven path for deployment status: a container
  becoming healthy publishes it and marks it `:running`; one that dies, is stopped or
  goes unhealthy is no longer `:running`. Continuous convergence (and
  recovery of any events missed while disconnected) is owned by
  `Homelab.Services.Reconciler`, which this listener nudges on every (re)connect. So is
  bringing back a row this listener marked down, once its container is up again.

  A container that goes down stays on the network Traefik reaches it on. Traefik leaves
  out a container that is not running or whose healthcheck has not passed, and looks up a
  container's address only when a container starts, dies or changes health, so one that was
  attached again after it started would have no working route until the next such event.
  """

  use GenServer
  require Logger

  alias Homelab.Backups.Hold
  alias Homelab.Docker.Client, as: DockerClient
  alias Homelab.Deployments
  alias Homelab.Services.ActivityLog
  alias Homelab.Services.Reconciler

  @pubsub_topic "deployments:status"
  @reconnect_base_ms 1_000
  @reconnect_max_ms 30_000

  # The events that say a workload is not up.
  @down_events ["die", "stop", "kill", "health_status: unhealthy"]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Returns the PubSub topic for deployment status changes."
  def topic, do: @pubsub_topic

  @exit_error "Container exited with code"

  @doc "Whether a deployment's `error_message` is the one this listener writes for an exit."
  @spec exit_error?(String.t() | nil) :: boolean()
  def exit_error?(@exit_error <> _code), do: true
  def exit_error?(_message), do: false

  @impl true
  def init(opts) do
    # Test seam: a `:docker_client` option scopes the Docker client to THIS
    # process (the façade reads `Process.get(:docker_client)` first), so tests
    # can drive the stream without mutating global config. No-op in production.
    if client = Keyword.get(opts, :docker_client), do: Process.put(:docker_client, client)

    state = %{
      stream_resp: nil,
      buffer: "",
      reconnect_attempts: 0,
      connected: false
    }

    {:ok, state, {:continue, :startup}}
  end

  @impl true
  def handle_continue(:startup, state) do
    send(self(), :connect)
    {:noreply, state}
  end

  @impl true
  def handle_info(:connect, state) do
    filters = %{
      "type" => ["container"],
      "label" => ["homelab.managed=true"]
    }

    case DockerClient.stream_events(filters) do
      {:ok, resp} ->
        Logger.info("[DockerEventListener] Connected to Docker event stream")
        # Recover any lifecycle events missed while we were disconnected.
        Reconciler.request_sync()

        {:noreply,
         %{state | stream_resp: resp, buffer: "", reconnect_attempts: 0, connected: true}}

      {:error, reason} ->
        Logger.warning(
          "[DockerEventListener] Failed to connect to Docker events: #{inspect(reason)}"
        )

        {:noreply, schedule_reconnect(state)}
    end
  end

  def handle_info(message, %{stream_resp: %Req.Response{} = resp} = state) do
    case Req.parse_message(resp, message) do
      {:ok, chunks} ->
        state = process_chunks(chunks, state)
        {:noreply, state}

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info(:reconnect, state) do
    send(self(), :connect)
    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, %{stream_resp: %Req.Response{} = resp}) do
    Req.cancel_async_response(resp)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp process_chunks([], state), do: state

  defp process_chunks([:done | _], state) do
    Logger.info("[DockerEventListener] Event stream closed, will reconnect")
    schedule_reconnect(state)
    %{state | stream_resp: nil, connected: false}
  end

  defp process_chunks([{:error, reason} | _], state) do
    Logger.warning("[DockerEventListener] Stream error: #{inspect(reason)}, will reconnect")
    schedule_reconnect(state)
    %{state | stream_resp: nil, connected: false}
  end

  defp process_chunks([{:data, data} | rest], state) do
    combined = state.buffer <> data
    {lines, remaining} = split_lines(combined)

    Enum.each(lines, fn line ->
      line = String.trim(line)

      if line != "" do
        case Jason.decode(line) do
          {:ok, event} ->
            handle_docker_event(event)

          {:error, _} ->
            Logger.debug("[DockerEventListener] Skipping malformed event line")
        end
      end
    end)

    process_chunks(rest, %{state | buffer: remaining})
  end

  defp process_chunks([{:trailers, _} | rest], state), do: process_chunks(rest, state)

  defp split_lines(data) do
    parts = String.split(data, "\n")

    case parts do
      [single] -> {[], single}
      lines -> {Enum.slice(lines, 0..-2//1), List.last(lines)}
    end
  end

  defp handle_docker_event(%{"Type" => "container", "Action" => action} = event) do
    attrs = get_in(event, ["Actor", "Attributes"]) || %{}
    deployment_id_str = attrs["homelab.deployment_id"]

    container_id = get_in(event, ["Actor", "ID"])

    if deployment_id_str do
      case Integer.parse(deployment_id_str) do
        {deployment_id, _} -> handle_unheld(event, action, deployment_id, container_id, attrs)
        :error -> :ok
      end
    end
  end

  defp handle_docker_event(_event), do: :ok

  # A backup stops the container on purpose and starts it again. The reconciler, asked to
  # look once the backup is done, says how that went.
  defp handle_unheld(event, action, deployment_id, container_id, attrs) do
    if Hold.covers?(deployment_id, event_time(event)),
      do: :ok,
      else: process_container_event(event, action, deployment_id, container_id, attrs)
  end

  defp event_time(%{"timeNano" => nanoseconds}) when is_integer(nanoseconds),
    do: nanoseconds |> div(1000) |> DateTime.from_unix!(:microsecond)

  defp event_time(%{"time" => seconds}) when is_integer(seconds),
    do: DateTime.from_unix!(seconds * 1_000_000, :microsecond)

  defp event_time(_event), do: DateTime.utc_now()

  defp process_container_event(event, action, deployment_id, container_id, attrs) do
    case Deployments.get_deployment(deployment_id) do
      {:ok, deployment} ->
        if from_deployments_container?(deployment, container_id, attrs) and
             not (action in @down_events and about_an_earlier_run?(deployment, event, attrs)),
           do: apply_event(action, deployment, attrs),
           else: :ok

      {:error, :not_found} ->
        :ok
    end
  end

  # More than one container carries a deployment's label while it is being replaced:
  # DockerEngine keeps the previous container, stopped, until the new one is proven, and
  # removes the new one if it is not. Once the row names a container, only that
  # container's events describe the deployment. The previous one's stop is the
  # deployment going down; a rejected replacement's removal is not.
  #
  # On Swarm the row names the SERVICE, and the event comes from one of its task
  # containers, which the daemon labels with `com.docker.swarm.service.id`.
  #
  # A row that names no container yet (a first deploy, an adoption before its cutover)
  # takes events from any container with its label, as it always has: its container's
  # id is not recorded until the deploy returns.
  defp from_deployments_container?(%{external_id: nil}, _container_id, _attrs), do: true
  defp from_deployments_container?(%{external_id: id}, id, _attrs), do: true

  defp from_deployments_container?(%{external_id: id}, _container_id, attrs),
    do: attrs["com.docker.swarm.service.id"] == id

  # Whether a workload that is running again is past the run this event is about. Events
  # are handled one after another, so a stop can be read after the release that replaced
  # the run has marked the deployment `:running`, and nothing would move the row back.
  #
  # A Swarm task is a run of its own, and another one running is the service up. A
  # container's runs share its id, so its last start is compared with the event's time.
  # Both times are the daemon's.
  defp about_an_earlier_run?(%{external_id: nil}, _event, _attrs), do: false

  defp about_an_earlier_run?(%{external_id: id}, event, attrs) do
    case Homelab.Config.orchestrator().get_service(id) do
      {:ok, %{state: :running} = service} ->
        case attrs["com.docker.swarm.task.id"] do
          nil -> started_after?(Map.get(service, :started_at), event_time(event))
          task -> Map.get(service, :runs, []) not in [[], [task]]
        end

      {:ok, _not_running} ->
        false

      {:error, :not_found} ->
        false

      {:error, reason} ->
        Logger.warning(
          "[DockerEventListener] #{id} could not be looked at (#{inspect(reason)}); " <>
            "taking the event as being about its current run"
        )

        false
    end
  end

  defp started_after?(nil, _time), do: false
  defp started_after?(started_at, time), do: DateTime.after?(started_at, time)

  # Whether this event moves the deployment's route as well as its status.
  #
  # Not for a Swarm task container. Attaching or detaching a Swarm service from a network
  # is a service update, which replaces its task, stopping the running one first. A task
  # stops in the middle of every update a deploy makes, and an update posted then
  # replaces the deploy's: Swarm keeps the spec it replaced as the one to roll back to,
  # so a deploy that then failed would roll back to its own failing spec. A task's
  # networks come from its service's spec, and the reconciler's ingress invariant,
  # which leaves a deployment alone while a release holds it, is what changes them.
  #
  # Nor while a release has the container in its hands: the route is the release's to grant.
  #
  # For a container the event's attributes carry its labels, which name the network its
  # route runs over.
  defp routes_follow_events?(deployment, attrs) do
    not Map.has_key?(attrs, "com.docker.swarm.service.id") and
      not Deployments.held_by_release?(deployment.id)
  end

  # A bare start no longer means "running". The container exists but is not yet
  # verified ready, so it stays inaccessible (:deploying). Readiness is signalled
  # by a healthcheck (health_status: healthy) or, for checkless containers, by the
  # reconciler's running-and-stable window. Fail-closed.
  defp apply_event("start", deployment, _attrs) do
    case transition_from_event(deployment, :deploying, [:pending]) do
      {:ok, _} -> broadcast_status(deployment.id, :deploying)
      {:noop, _} -> :ok
    end
  end

  # Verified ready: grant the public route (ingress only) and mark running.
  defp apply_event("health_status: healthy", deployment, attrs) do
    case transition_from_event(deployment, :running, [:pending, :deploying, :running]) do
      {:ok, updated} ->
        if routes_follow_events?(deployment, attrs),
          do: Deployments.publish_deployment(updated, attrs)

        broadcast_status(deployment.id, :running)

        if deployment.status != :running do
          ActivityLog.info("deploy", "#{deployment.app_template.name} is healthy and live", %{
            deployment_id: deployment.id
          })
        end

      {:noop, _} ->
        :ok
    end
  end

  # An app already reported down says nothing new by it: one that crashes again and again
  # may go unhealthy in every run.
  defp apply_event("health_status: unhealthy", %{status: status}, _attrs)
       when status in [:failed, :stopped],
       do: :ok

  # Sustained unhealthy: demote so it can recover.
  defp apply_event("health_status: unhealthy", deployment, _attrs) do
    case transition_from_event(deployment, :deploying, [:running]) do
      {:ok, _} -> broadcast_status(deployment.id, :deploying)
      {:noop, _} -> :ok
    end

    ActivityLog.warn("deploy", "#{deployment.app_template.name} health check: unhealthy", %{
      deployment_id: deployment.id
    })
  end

  defp apply_event("die", deployment, attrs) do
    exit_code = parse_exit_code(attrs["exitCode"])

    cond do
      deployment.status in [:stopped, :removing] ->
        :ok

      exit_code == 0 ->
        mark_stopped(deployment)

      true ->
        error_msg = "#{@exit_error} #{exit_code}"

        case transition_from_event(deployment, :failed, [:pending, :deploying, :running],
               error: error_msg
             ) do
          {:ok, _} ->
            broadcast_status(deployment.id, :failed)

            ActivityLog.error("deploy", "#{deployment.app_template.name} failed: #{error_msg}", %{
              deployment_id: deployment.id
            })

          {:noop, _} ->
            :ok
        end
    end
  end

  # SIGHUP asks a container to read its files again. One that ends on it says so with `die`.
  defp apply_event("kill", _deployment, %{"signal" => "1"}), do: :ok

  defp apply_event(action, deployment, _attrs) when action in ["stop", "kill"],
    do: mark_stopped(deployment)

  defp apply_event(_action, _deployment, _attrs), do: :ok

  defp mark_stopped(deployment) do
    case transition_from_event(deployment, :stopped, [:pending, :deploying, :running]) do
      {:ok, _} -> broadcast_status(deployment.id, :stopped)
      {:noop, _} -> :ok
    end
  end

  # Written only while the row names the container it named when the event was matched to it.
  defp transition_from_event(deployment, to, from_states, opts \\ []) do
    opts = Keyword.put(opts, :container, deployment.external_id)
    Deployments.transition_status(deployment, to, from_states, opts)
  end

  defp parse_exit_code(nil), do: 1

  defp parse_exit_code(code) when is_integer(code), do: code

  defp parse_exit_code(code) when is_binary(code) do
    case Integer.parse(code) do
      {n, _} -> n
      :error -> 1
    end
  end

  defp broadcast_status(deployment_id, status) do
    Phoenix.PubSub.broadcast(
      Homelab.PubSub,
      @pubsub_topic,
      {:deployment_status, deployment_id, status}
    )
  end

  defp schedule_reconnect(state) do
    attempts = state.reconnect_attempts + 1
    delay = min(@reconnect_base_ms * round(:math.pow(2, min(attempts, 10))), @reconnect_max_ms)
    Process.send_after(self(), :reconnect, delay)
    %{state | reconnect_attempts: attempts, connected: false, stream_resp: nil}
  end
end
