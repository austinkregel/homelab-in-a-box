defmodule HomelabWeb.ActivityLive do
  use HomelabWeb, :live_view

  alias Homelab.Tenants
  alias Homelab.Audit
  alias Homelab.Deployments

  # The page lists the newest this many events.
  @listed 100

  @impl true
  def mount(_params, _session, socket) do
    tenants = Tenants.list_active_tenants()
    activities = Audit.list_recent(@listed)

    socket =
      socket
      |> assign(:page_title, "Activity")
      |> assign(:tenants, tenants)
      |> assign(:activities, activities)
      |> assign(:total_count, Audit.count())
      |> assign(:subjects, subjects_for(activities))
      |> assign(:warning_count, level_count(activities, :warn))
      |> assign(:error_count, level_count(activities, :error))

    {:ok, socket}
  end

  # The deployments these entries are ABOUT, resolved once for the page.
  #
  # Every writer already passes `deployment_id` in the metadata, and the row it produced
  # rendered as "deploy #98" — an internal id, on the one page whose whole job is to say
  # what happened to what. One query for a hundred rows.
  defp subjects_for(activities) do
    activities
    |> Enum.flat_map(&List.wrap(subject_id(&1)))
    |> Enum.uniq()
    |> Deployments.by_ids()
  end

  defp subject_id(%{metadata: %{"deployment_id" => id}}) when is_integer(id), do: id

  defp subject_id(%{metadata: %{"deployment_id" => id}}) when is_binary(id) do
    case Integer.parse(id) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp subject_id(_activity), do: nil

  # What actually happened, in the words the writer used. `ActivityLog.push/4` has always
  # carried a written message — "Sonarr deployed", "gluetun: the container whose network
  # it shares was replaced" — and `persist_to_audit/4` files it under `metadata.message`,
  # where this page was not looking. It rendered the ACTION instead, so a hundred distinct
  # events collapsed into a wall of "Deploy Info" over "deploy #98".
  #
  # Rows written straight through `Audit.log/4` carry no message; those still fall back to
  # the humanized action, which for them is the whole of what is known.
  defp message(%{metadata: %{"message" => message}}) when is_binary(message) and message != "",
    do: message

  defp message(activity), do: format_action(activity.action)

  # `ActivityLog` writes `"<source>.<level>"`. The level decides the colour, because an
  # error and a routine info line were previously the same purple bolt — the page showed
  # that something failed only if you read the sentence it was not printing.
  defp level(%{action: action}) when is_binary(action) do
    case action |> String.split(".") |> List.last() do
      "error" -> :error
      "warn" -> :warn
      _ -> :info
    end
  end

  defp level(_activity), do: :info

  defp tone(:error), do: "error"
  defp tone(:warn), do: "warning"
  defp tone(:info), do: "info"

  defp status_word(:error), do: "Error"
  defp status_word(:warn), do: "Warning"
  defp status_word(:info), do: "Info"

  defp level_count(activities, level), do: Enum.count(activities, &(level(&1) == level))

  # The header counts the events listed. When there are more than the page lists, it says
  # how many of how many; the warning and error counts stay over the events listed.
  defp events_label(listed, total) when total > listed, do: "Latest #{listed} of #{total} events"
  defp events_label(listed, _total), do: count_label(listed, "event")

  defp count_label(1, word), do: "1 #{word}"
  defp count_label(count, word), do: "#{count} #{word}s"

  defp action_icon(%{action: action} = activity) when is_binary(action) do
    case level(activity) do
      :error -> "hero-exclamation-triangle"
      :warn -> "hero-exclamation-circle"
      :info -> source_icon(action |> String.split(".") |> List.first())
    end
  end

  defp action_icon(_activity), do: "hero-bolt"

  defp source_icon("deploy"), do: "hero-rocket-launch"
  defp source_icon("deployment"), do: "hero-rocket-launch"
  defp source_icon("backup"), do: "hero-archive-box"
  defp source_icon("dns"), do: "hero-globe-alt"
  defp source_icon("domain"), do: "hero-globe-alt"
  defp source_icon("reconciler"), do: "hero-arrow-path"
  defp source_icon(_source), do: "hero-bolt"

  # The trail under the message: where it came from, and which deployment it is about by
  # NAME. Falls back to the raw resource only when the id resolves to nothing — a row
  # about a deployment that has since been deleted still says what it can. Then who did it,
  # when a user did.
  defp context_line(activity, subjects) do
    [source_label(activity), subject_label(activity, subjects), actor_label(activity)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp actor_label(%{user: %{email: email}}) when is_binary(email), do: email
  defp actor_label(_activity), do: nil

  defp source_label(%{action: action}) when is_binary(action),
    do: action |> String.split(".") |> List.first() |> format_action()

  defp source_label(%{resource_type: type}), do: type

  defp subject_label(activity, subjects) do
    case Map.get(subjects, subject_id(activity)) do
      %{app_template: %{name: name}} when is_binary(name) and name != "" -> name
      %{app_template: %{slug: slug}} when is_binary(slug) and slug != "" -> slug
      _ -> fallback_subject(activity)
    end
  end

  defp fallback_subject(%{resource_id: id}) when is_integer(id), do: "##{id}"
  defp fallback_subject(_activity), do: nil

  defp format_relative_time(datetime) do
    diff_sec = DateTime.diff(DateTime.utc_now(), datetime, :second)

    cond do
      diff_sec < 60 -> "just now"
      diff_sec < 3600 -> "#{div(diff_sec, 60)}m ago"
      diff_sec < 86400 -> "#{div(diff_sec, 3600)}h ago"
      diff_sec < 604_800 -> "#{div(diff_sec, 86400)}d ago"
      true -> Calendar.strftime(datetime, "%b %d, %Y")
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      page_title={@page_title}
      tenants={@tenants}
      current_user={@current_user}
      notification_count={@notification_count}
      notifications={@notifications}
      system_status={@system_status}
    >
      <div id="activity-page" class="flex flex-col gap-6">
        <.page_header id="activity-header" title="Activity Log">
          <:fact>
            <span id="activity-count">{events_label(length(@activities), @total_count)}</span>
          </:fact>
          <:fact :if={@warning_count > 0}>
            <.state id="activity-warnings" tone="warning">
              {count_label(@warning_count, "warning")}
            </.state>
          </:fact>
          <:fact :if={@error_count > 0}>
            <.state id="activity-errors" tone="error">{count_label(@error_count, "error")}</.state>
          </:fact>
        </.page_header>

        <.empty_state
          :if={@activities == []}
          id="activity-empty"
          icon="hero-clock"
          title="No activity yet"
        >
          Activity will appear here as you deploy apps and perform actions.
        </.empty_state>

        <.item_list :if={@activities != []} id="activity-list">
          <.list_item
            :for={activity <- @activities}
            id={"activity-#{activity.id}"}
            tone={tone(level(activity))}
            status={status_word(level(activity))}
            status_icon={action_icon(activity)}
          >
            <:title><span class="break-words">{message(activity)}</span></:title>
            <:sub>{context_line(activity, @subjects)}</:sub>
            <:meta width="220px">{format_relative_time(activity.inserted_at)}</:meta>
          </.list_item>
        </.item_list>
      </div>
    </Layouts.app>
    """
  end

  defp format_action(action) when is_binary(action) do
    action
    |> String.replace(".", " ")
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map(&String.capitalize/1)
    |> Enum.join(" ")
  end

  defp format_action(action), do: to_string(action)
end
