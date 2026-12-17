defmodule Homelab.Services.ActivityLog do
  @moduledoc """
  In-memory ring buffer of recent system activity events.

  Stores the last N events so the dashboard can display a live
  activity feed without needing to tail server logs. Events are
  also broadcast via PubSub for real-time UI updates.
  """

  use Agent
  require Logger

  @max_events 100
  @pubsub_topic "activity:feed"

  def start_link(_opts) do
    Agent.start_link(fn -> [] end, name: __MODULE__)
  end

  @doc "Returns the PubSub topic for subscribing to activity events."
  def topic, do: @pubsub_topic

  @doc """
  Pushes a new event, broadcasts via PubSub, and persists to the audit log.

  A write the database refuses does not raise here: the feed gets a second, `:error`
  event saying the first was not saved, and the caller carries on, because what the event
  describes has already happened. Metadata that can't be stored at all raises.
  """
  def push(level, source, message, metadata \\ %{}) do
    event = record(level, source, message, metadata)
    persist_to_audit(event)
    event
  end

  defp record(level, source, message, metadata) do
    event = %{
      id: System.unique_integer([:positive, :monotonic]),
      level: level,
      source: source,
      message: message,
      metadata: metadata,
      timestamp: DateTime.utc_now()
    }

    Agent.update(__MODULE__, fn events ->
      [event | events] |> Enum.take(@max_events)
    end)

    Phoenix.PubSub.broadcast(
      Homelab.PubSub,
      @pubsub_topic,
      {:activity_event, event}
    )

    event
  end

  @doc "Returns the most recent `count` events."
  def recent(count \\ 20) do
    Agent.get(__MODULE__, fn events ->
      Enum.take(events, count)
    end)
  end

  @doc "Returns all stored events."
  def all do
    Agent.get(__MODULE__, & &1)
  end

  def info(source, message, metadata \\ %{}), do: push(:info, source, message, metadata)
  def warn(source, message, metadata \\ %{}), do: push(:warn, source, message, metadata)
  def error(source, message, metadata \\ %{}), do: push(:error, source, message, metadata)

  # Callers push an event after the thing it describes has already happened, and most of
  # them still have work to do: the deploy path records the row and DNS after its
  # "deployed" event, a release step's raise rolls back a step that succeeded, and the
  # Docker event listener and registrar syncer are GenServers. So a write the database
  # refuses (a changeset error, a Postgres error, a lost connection) is reported on the
  # feed instead of raised. That report is not written to the audit table itself: the
  # write that just failed would most likely fail again.
  #
  # Anything else (metadata that can't be encoded, say) is the caller's bug and raises.
  defp persist_to_audit(%{level: level, source: source, message: message, metadata: metadata}) do
    action = "#{source}.#{level}"
    resource_id = if metadata[:deployment_id], do: to_string(metadata[:deployment_id])

    result =
      try do
        Homelab.Audit.log(action, source, resource_id,
          metadata: Map.put(metadata, :message, message)
        )
      rescue
        error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
      end

    case result do
      {:ok, _entry} ->
        :ok

      {:error, reason} ->
        unsaved = "Couldn't save to the activity history: #{action}: #{describe(reason)}"
        Logger.error(unsaved)
        _ = record(:error, source, unsaved, metadata)
        :ok
    end
  end

  defp describe(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
    |> Enum.flat_map(fn {field, messages} -> Enum.map(messages, &"#{field} #{&1}") end)
    |> Enum.join(", ")
  end

  defp describe(exception) when is_exception(exception), do: Exception.message(exception)
end
