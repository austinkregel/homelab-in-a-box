defmodule HomelabWeb.SpaceLive do
  use HomelabWeb, :live_view

  alias Homelab.Tenants
  alias Homelab.Deployments
  alias Homelab.Deployments.Access
  alias HomelabWeb.DeploymentLive.Components, as: DeploymentComponents

  # The order the header states its counts in.
  @count_order [:running, :stopped, :failed, :pending, :deploying, :removing]

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case Tenants.get_tenant(String.to_integer(id)) do
      {:ok, space} ->
        if connected?(socket), do: :timer.send_interval(5000, self(), :refresh)

        deployments = Deployments.list_deployments_for_tenant(space.id)
        all_tenants = Tenants.list_active_tenants()

        counts =
          Enum.group_by(deployments, & &1.status)
          |> Map.new(fn {status, deps} -> {status, length(deps)} end)

        socket =
          socket
          |> assign(:page_title, space.name)
          |> assign(:space, space)
          |> assign(:tenants, all_tenants)
          |> assign(:deployments, deployments)
          |> assign(:counts, counts)
          |> assign(:editing, false)

        {:ok, socket}

      {:error, :not_found} ->
        {:ok,
         socket
         |> put_flash(:error, "Space not found")
         |> redirect(to: ~p"/")}
    end
  end

  @impl true
  def handle_info(:refresh, socket) do
    deployments = Deployments.list_deployments_for_tenant(socket.assigns.space.id)

    counts =
      Enum.group_by(deployments, & &1.status)
      |> Map.new(fn {status, deps} -> {status, length(deps)} end)

    {:noreply,
     socket
     |> assign(:deployments, deployments)
     |> assign(:counts, counts)}
  end

  @impl true
  def handle_event("navigate", %{"to" => path}, socket) do
    {:noreply, push_navigate(socket, to: path)}
  end

  def handle_event("open_edit", _params, socket) do
    {:noreply, assign(socket, :editing, true)}
  end

  def handle_event("close_edit", _params, socket) do
    {:noreply, assign(socket, :editing, false)}
  end

  def handle_event("save_space", %{"name" => name}, socket) do
    case Tenants.update_tenant(socket.assigns.space, %{name: name}) do
      {:ok, space} ->
        {:noreply,
         socket
         |> assign(:space, space)
         |> assign(:page_title, space.name)
         |> assign(:editing, false)
         |> put_flash(:info, "Space renamed.")}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Failed to rename space.")}
    end
  end

  def handle_event("delete_space", _params, socket) do
    space = socket.assigns.space

    case Deployments.list_deployments_for_tenant(space.id) do
      [] ->
        case Tenants.delete_tenant(space) do
          {:ok, _} ->
            {:noreply,
             socket
             |> put_flash(:info, "Space \"#{space.name}\" deleted.")
             |> push_navigate(to: ~p"/")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to delete space.")}
        end

      _deployments ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Move or delete this space's deployments before deleting it."
         )}
    end
  end

  def handle_event("stop", %{"id" => id}, socket) do
    deployment = Deployments.get_deployment!(String.to_integer(id))

    case Deployments.stop_deployment(deployment) do
      {:ok, _} -> {:noreply, put_flash(socket, :info, "#{deployment.app_template.name} stopped.")}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Failed to stop.")}
    end
  end

  def handle_event("start", %{"id" => id}, socket) do
    deployment = Deployments.get_deployment!(String.to_integer(id))

    case Deployments.start_deployment(deployment) do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, "#{deployment.app_template.name} starting.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to start.")}
    end
  end

  def handle_event("restart", %{"id" => id}, socket) do
    deployment = Deployments.get_deployment!(String.to_integer(id))

    case Deployments.restart_deployment(deployment) do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, "#{deployment.app_template.name} restarting.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to restart.")}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    deployment = Deployments.get_deployment!(String.to_integer(id))

    case Deployments.destroy_deployment(deployment) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "#{deployment.app_template.name} deleted.")
         |> assign(
           :deployments,
           Deployments.list_deployments_for_tenant(socket.assigns.space.id)
         )}

      {:error, {:undeploy_failed, _reason}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not remove #{deployment.app_template.name}'s container, so it was kept. Retry once Docker is reachable."
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to delete #{deployment.app_template.name}.")}
    end
  end

  @impl true
  def render(assigns) do
    counts = assigns.counts

    assigns =
      assign(
        assigns,
        :header_counts,
        for(status <- @count_order, Map.has_key?(counts, status), do: {status, counts[status]})
      )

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
      <:context>
        <.context_bar id="space-context" title={@space.name}>
          <:crumb id="space-crumb-spaces" navigate={~p"/spaces"}>Spaces</:crumb>
        </.context_bar>
      </:context>

      <.page_header id="space-header" title={@space.name}>
        <:fact class="hl-mono"><span id="space-slug">{@space.slug}</span></:fact>
        <:fact><span id="space-app-count">{app_count(length(@deployments))}</span></:fact>
        <:fact :for={{status, count} <- @header_counts}>
          <.state id={"space-count-#{status}"} tone={state_tone(status)}>
            {count} {String.downcase(DeploymentComponents.format_status(status))}
          </.state>
        </:fact>
        <:actions>
          <.link
            id="space-deploy-app"
            navigate={~p"/catalog"}
            class="hl-btn hl-btn-primary hl-btn-lifted"
          >
            <.icon name="hero-plus" class="hl-icon size-4" />Deploy app
          </.link>
          <.overflow_menu
            id="space-menu"
            label={"Actions for #{@space.name}"}
            menu_label={@space.name}
          >
            <:item id="space-rename" icon="hero-pencil-square-mini" on_click="open_edit">
              Rename space…
            </:item>
            <:item
              id="space-delete"
              icon="hero-trash-mini"
              danger
              on_click="delete_space"
              data-confirm={"Delete the space \"#{@space.name}\"? This cannot be undone."}
            >
              Delete space
            </:item>
          </.overflow_menu>
        </:actions>
      </.page_header>

      <.empty_state
        :if={@deployments == []}
        id="space-empty"
        icon="hero-cube"
        title="No apps deployed yet"
      >
        Visit the catalog to deploy your first app to this space.
        <.link id="space-empty-catalog" navigate={~p"/catalog"}>Browse Catalog</.link>
      </.empty_state>

      <.item_list :if={@deployments != []} id="space-apps">
        <.list_item
          :for={deployment <- @deployments}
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
          <%!-- The image this deployment RUNS, not the one its template names: an
                `image_override` (what a version bump writes) makes those two different,
                and the template's is then a value nothing is using. --%>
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
              >
                Start
              </:item>
              <:item
                :if={deployment.status == :running}
                id={"app-#{deployment.id}-stop"}
                icon="hero-stop-mini"
                on_click="stop"
                phx-value-id={deployment.id}
              >
                Stop
              </:item>
              <:item
                :if={deployment.status == :running && deployment.external_id}
                id={"app-#{deployment.id}-restart"}
                icon="hero-arrow-path-mini"
                on_click="restart"
                phx-value-id={deployment.id}
              >
                Restart
              </:item>
              <:item
                id={"app-#{deployment.id}-details"}
                icon="hero-chevron-right-mini"
                on_click={JS.navigate(~p"/deployments/#{deployment.id}")}
              >
                Details
              </:item>
            </.overflow_menu>
          </:actions>
        </.list_item>
      </.item_list>

      <section :if={@deployments != []} id="space-topology">
        <.section_heading title="Infrastructure topology" />
        <% topo = HomelabWeb.Topology.from_tenant(@deployments) %>
        <.topology id="space-topology-graph" nodes={topo.nodes} edges={topo.edges} />
      </section>

      <.dialog
        :if={@editing}
        id="rename-space-dialog"
        icon="hero-pencil-square"
        title="Rename space"
        on_cancel="close_edit"
      >
        <form id="rename-space-form" phx-submit="save_space">
          <.input id="rename-space-name" name="name" value={@space.name} label="Name" required />
        </form>
        <:actions>
          <button id="rename-space-cancel" type="button" class="hl-btn" phx-click="close_edit">
            Cancel
          </button>
          <button
            id="rename-space-submit"
            type="submit"
            form="rename-space-form"
            class="hl-btn hl-btn-primary"
          >
            Save
          </button>
        </:actions>
      </.dialog>
    </Layouts.app>
    """
  end

  defp app_count(0), do: "No apps"
  defp app_count(1), do: "1 app"
  defp app_count(n), do: "#{n} apps"

  # A failed row says why; any other row names where it is served, when it is.
  defp row_sub(%{status: :failed, error_message: message}) when is_binary(message),
    do: message

  defp row_sub(%{domain: domain}), do: domain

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
