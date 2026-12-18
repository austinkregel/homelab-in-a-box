defmodule HomelabWeb.AppsLive do
  @moduledoc """
  Every deployment on the box, one list per space.

  The app had no such page. A deployment could be reached from its space, or from
  the first ten rows of the Dashboard, which meant the most-repeated question an
  operator has — "where is the app I am thinking about" — had no reliable answer
  past ten apps.

  Spaces are listed by name; inside each, what needs attention sorts first.

  Filtering happens in memory rather than in the query. A homelab holds tens of
  deployments, not thousands, and the list is already fully loaded and preloaded
  to render the rows.
  """
  use HomelabWeb, :live_view

  alias Homelab.Deployments
  alias Homelab.Deployments.Access
  alias Homelab.Tenants
  alias HomelabWeb.DeploymentLifecycle
  alias HomelabWeb.DeploymentLive.Components, as: DeploymentComponents

  # The order the header states its counts in.
  @count_order [:running, :stopped, :failed, :pending, :deploying, :removing]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: :timer.send_interval(5000, self(), :refresh)

    {:ok,
     socket
     |> assign(:page_title, "Apps")
     |> assign(:tenants, Tenants.list_active_tenants())
     |> assign(:query, "")
     |> assign(:space_id, nil)
     |> DeploymentLifecycle.init()
     |> load_deployments()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    space_id =
      case Integer.parse(params["space"] || "") do
        {id, ""} -> id
        _ -> nil
      end

    {:noreply,
     socket
     |> assign(:query, params["q"] || "")
     |> assign(:space_id, space_id)}
  end

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load_deployments(socket)}

  @impl true
  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, push_patch(socket, to: path_for(q, socket.assigns.space_id))}
  end

  def handle_event("filter_space", %{"id" => id}, socket) do
    space_id = if id == "", do: nil, else: String.to_integer(id)
    {:noreply, push_patch(socket, to: path_for(socket.assigns.query, space_id))}
  end

  def handle_event("start", %{"id" => id}, socket), do: act(socket, id, :start)
  def handle_event("stop", %{"id" => id}, socket), do: act(socket, id, :stop)
  def handle_event("restart", %{"id" => id}, socket), do: act(socket, id, :restart)

  @impl true
  def handle_async({DeploymentLifecycle, _id} = key, result, socket) do
    {:noreply, socket |> DeploymentLifecycle.finish(key, result) |> load_deployments()}
  end

  defp act(socket, id, action) do
    deployment = Deployments.get_deployment!(String.to_integer(id))
    {:noreply, DeploymentLifecycle.run(socket, deployment, action)}
  end

  defp path_for(query, space_id) do
    params =
      %{}
      |> maybe_put("q", query)
      |> maybe_put("space", space_id && to_string(space_id))

    ~p"/apps?#{params}"
  end

  defp maybe_put(params, _key, value) when value in [nil, ""], do: params
  defp maybe_put(params, key, value), do: Map.put(params, key, value)

  defp load_deployments(socket), do: assign(socket, :deployments, Deployments.list_deployments())

  # `list_deployments/0` already sorts by attention, so filtering preserves it.
  defp visible(deployments, query, space_id) do
    deployments
    |> Enum.filter(&(space_id == nil or &1.tenant_id == space_id))
    |> Enum.filter(&matches?(&1, String.trim(query)))
  end

  defp matches?(_deployment, ""), do: true

  defp matches?(deployment, query) do
    q = String.downcase(query)

    [
      deployment.app_template && deployment.app_template.name,
      # Searched on the image it RUNS. Matching only the template's meant typing the tag
      # you can see on the card found nothing, the moment a version bump set an override.
      deployment.app_template && Access.effective_image(deployment),
      deployment.tenant && deployment.tenant.name,
      deployment.domain,
      to_string(deployment.status)
    ]
    |> Enum.any?(fn field -> is_binary(field) and String.contains?(String.downcase(field), q) end)
  end

  # One group per space, by name. `Enum.group_by/2` keeps each group in the order it was
  # given, so the attention order of `list_deployments/0` holds inside every space.
  defp by_space(deployments) do
    deployments
    |> Enum.group_by(& &1.tenant)
    |> Enum.sort_by(fn {tenant, _} -> String.downcase(tenant.name) end)
  end

  defp status_counts(deployments) do
    counts = Enum.frequencies_by(deployments, & &1.status)

    for status <- @count_order, Map.get(counts, status, 0) > 0 do
      {status, Map.fetch!(counts, status)}
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:groups, by_space(visible(assigns.deployments, assigns.query, assigns.space_id)))
      |> assign(:space_count, assigns.deployments |> Enum.uniq_by(& &1.tenant_id) |> length())
      |> assign(:counts, status_counts(assigns.deployments))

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
      <.page_header id="apps-header" title="Apps">
        <:fact>
          <span id="apps-count">{apps_in_spaces(length(@deployments), @space_count)}</span>
        </:fact>
        <:fact :for={{status, count} <- @counts}>
          <.state id={"apps-count-#{status}"} tone={state_tone(status)}>
            {count} {String.downcase(DeploymentComponents.format_status(status))}
          </.state>
        </:fact>
        <:actions>
          <form id="apps-search" phx-change="search" phx-submit="search" class="hl-search">
            <.icon name="hero-magnifying-glass" class="hl-icon size-4" />
            <input
              id="apps-search-input"
              class="hl-input"
              type="search"
              name="q"
              value={@query}
              placeholder="Find an app or domain"
              aria-label="Find an app or domain"
              autocomplete="off"
              phx-debounce="150"
            />
          </form>
          <.link
            id="apps-deploy"
            navigate={~p"/catalog"}
            class="hl-btn hl-btn-primary hl-btn-lifted"
          >
            <.icon name="hero-plus" class="hl-icon size-4" />Deploy app
          </.link>
        </:actions>
      </.page_header>

      <.empty_state :if={@deployments == []} id="apps-empty" icon="hero-cube" title="No apps yet">
        Deploy something from the catalog to see it here.
      </.empty_state>

      <.empty_state
        :if={@deployments != [] and @groups == []}
        id="apps-no-match"
        icon="hero-magnifying-glass"
        title="Nothing matches"
      >
        Try a different search, or clear the space filter.
        <.link id="apps-clear-filters" patch={~p"/apps"}>Show every app</.link>
      </.empty_state>

      <.item_list :for={{tenant, deployments} <- @groups} id={"apps-space-#{tenant.id}"}>
        <.list_head
          id={"apps-space-#{tenant.id}-head"}
          icon="hero-folder"
          title={tenant.name}
          sub={app_count(length(deployments))}
          navigate={~p"/spaces/#{tenant.id}"}
        >
          <:actions>
            <.overflow_menu
              id={"apps-space-#{tenant.id}-menu"}
              label={"Actions for #{tenant.name}"}
              menu_label={tenant.name}
            >
              <:item
                :if={@space_id != tenant.id}
                id={"apps-space-#{tenant.id}-only"}
                icon="hero-funnel"
                on_click="filter_space"
                phx-value-id={tenant.id}
              >
                Show only {tenant.name}
              </:item>
              <:item
                :if={@space_id == tenant.id}
                id={"apps-space-#{tenant.id}-all"}
                icon="hero-funnel"
                on_click="filter_space"
                phx-value-id=""
              >
                Show every space
              </:item>
            </.overflow_menu>
          </:actions>
        </.list_head>

        <.list_item
          :for={deployment <- deployments}
          id={"app-#{deployment.id}"}
          tone={item_tone(deployment.status)}
          status={DeploymentComponents.format_status(deployment.status)}
          status_icon={item_icon(deployment.status)}
        >
          <:title>
            <.link
              navigate={~p"/deployments/#{deployment.id}"}
              class="inline-flex max-w-full items-center gap-2"
            >
              <img
                :if={deployment.app_template.logo_url}
                src={deployment.app_template.logo_url}
                alt=""
                class="size-5 flex-none rounded-sm object-contain"
              />
              <span class="truncate">{deployment.app_template.name}</span>
            </.link>
          </:title>
          <:sub :if={row_sub(deployment)}>
            <span id={"app-#{deployment.id}-sub"} title={row_sub(deployment)}>
              {row_sub(deployment)}
            </span>
          </:sub>
          <:mono>{Access.effective_image(deployment)}</:mono>
          <:meta width="220px">{relative_time(deployment.last_reconciled_at)}</:meta>
          <:actions>
            <.overflow_menu
              id={"app-#{deployment.id}-menu"}
              label={"Actions for #{deployment.app_template.name}"}
              menu_label={deployment.app_template.name}
            >
              <:item
                :if={deployment.status in [:stopped, :failed]}
                id={"app-#{deployment.id}-start"}
                icon="hero-play-mini"
                on_click="start"
                phx-value-id={deployment.id}
                disabled={DeploymentLifecycle.busy?(@lifecycle_pending, deployment.id)}
              >
                {DeploymentLifecycle.label(@lifecycle_pending, deployment.id, :start, "Start")}
              </:item>
              <:item
                :if={deployment.status == :running}
                id={"app-#{deployment.id}-stop"}
                icon="hero-stop-mini"
                on_click="stop"
                phx-value-id={deployment.id}
                disabled={DeploymentLifecycle.busy?(@lifecycle_pending, deployment.id)}
              >
                {DeploymentLifecycle.label(@lifecycle_pending, deployment.id, :stop, "Stop")}
              </:item>
              <:item
                :if={deployment.status == :running && deployment.external_id}
                id={"app-#{deployment.id}-restart"}
                icon="hero-arrow-path-mini"
                on_click="restart"
                phx-value-id={deployment.id}
                disabled={DeploymentLifecycle.busy?(@lifecycle_pending, deployment.id)}
              >
                {DeploymentLifecycle.label(@lifecycle_pending, deployment.id, :restart, "Restart")}
              </:item>
              <:item
                id={"app-#{deployment.id}-space"}
                icon="hero-folder-mini"
                on_click={JS.navigate(~p"/spaces/#{deployment.tenant_id}")}
              >
                Open {tenant.name}
              </:item>
            </.overflow_menu>
          </:actions>
        </.list_item>
      </.item_list>
    </Layouts.app>
    """
  end

  defp apps_in_spaces(0, _spaces), do: "No apps"

  defp apps_in_spaces(apps, spaces),
    do: "#{app_count(apps)} in #{spaces} #{if spaces == 1, do: "space", else: "spaces"}"

  defp app_count(1), do: "1 app"
  defp app_count(n), do: "#{n} apps"

  # A failed row says why, and so does a child stopped by its donor's stop; any other row
  # names where it is served, when it is.
  defp row_sub(%{status: :failed, error_message: message}) when is_binary(message),
    do: message

  defp row_sub(deployment),
    do:
      DeploymentLifecycle.donor_stop_reason(deployment, deployment.network_parent) ||
        deployment.domain

  defp state_tone(:running), do: "success"
  defp state_tone(:stopped), do: "subtle"
  defp state_tone(:pending), do: "warning"
  defp state_tone(:deploying), do: "info"
  defp state_tone(status) when status in [:failed, :removing], do: "error"

  defp item_tone(:running), do: "success"
  defp item_tone(:stopped), do: "faint"
  defp item_tone(:pending), do: "warning"
  defp item_tone(:deploying), do: "info"
  defp item_tone(status) when status in [:failed, :removing], do: "error"

  defp item_icon(:deploying), do: "hero-arrow-path-mini"
  defp item_icon(:removing), do: "hero-minus-circle-mini"
  defp item_icon(_status), do: nil

  defp relative_time(nil), do: "never reconciled"

  defp relative_time(%DateTime{} = dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 5 -> "just now"
      diff < 60 -> "#{diff}s ago"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86400 -> "#{div(diff, 3600)}h ago"
      true -> Calendar.strftime(dt, "%Y-%m-%d %H:%M")
    end
  end

  defp relative_time(_), do: "—"
end
