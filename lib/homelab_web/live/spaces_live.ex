defmodule HomelabWeb.SpacesLive do
  @moduledoc """
  The index for spaces.

  Spaces were reachable only as sidebar rows, and could only be created from a
  modal on the Dashboard — so there was nowhere to see them all, and nowhere
  obvious to make one. Suspended and archived spaces appear here too; the sidebar
  lists only active ones, which otherwise left them with no route at all.
  """
  use HomelabWeb, :live_view

  alias Homelab.Deployments
  alias Homelab.Tenants
  alias Homelab.Tenants.Tenant
  alias HomelabWeb.DeploymentLive.Components, as: DeploymentComponents

  # The order a space's sub-line states its counts in.
  @count_order [:running, :stopped, :failed, :pending, :deploying, :removing]

  # A space's row takes the state of its app that most needs attention; stopped apps only
  # set it when nothing in the space is running.
  @state_precedence [:failed, :removing, :pending, :deploying, :running, :stopped]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Spaces")
     |> assign(:show_create, false)
     |> assign(:space_form, to_form(Tenants.change_tenant(%Tenant{})))
     |> load_spaces()}
  end

  @impl true
  def handle_event("open_create", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_create, true)
     |> assign(:space_form, to_form(Tenants.change_tenant(%Tenant{})))}
  end

  def handle_event("close_create", _params, socket),
    do: {:noreply, assign(socket, :show_create, false)}

  def handle_event("validate_space", %{"tenant" => params}, socket) do
    form =
      %Tenant{}
      |> Tenants.change_tenant(params)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, :space_form, form)}
  end

  def handle_event("save_space", %{"tenant" => params}, socket) do
    case Tenants.create_tenant(params) do
      {:ok, tenant} ->
        {:noreply,
         socket
         |> assign(:show_create, false)
         |> load_spaces()
         |> put_flash(:info, "Space \"#{tenant.name}\" created.")}

      {:error, changeset} ->
        {:noreply, assign(socket, :space_form, to_form(changeset))}
    end
  end

  defp load_spaces(socket) do
    spaces = Enum.sort_by(Tenants.list_tenants(), &String.downcase(&1.name))
    deployments = Deployments.list_deployments()

    socket
    |> assign(:spaces, spaces)
    |> assign(:tenants, Enum.filter(spaces, &(&1.status == :active)))
    |> assign(:by_space, Enum.group_by(deployments, & &1.tenant_id))
    |> assign(:app_total, length(deployments))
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
      <.page_header id="spaces-header" title="Spaces">
        <:fact><span id="spaces-count">{count_of(length(@spaces), "space")}</span></:fact>
        <:fact><span id="spaces-app-count">{count_of(@app_total, "app")}</span></:fact>
        <:actions>
          <button
            id="new-space-button"
            type="button"
            phx-click="open_create"
            class="hl-btn hl-btn-primary hl-btn-lifted"
          >
            <.icon name="hero-plus" class="hl-icon size-4" />New space
          </button>
        </:actions>
      </.page_header>

      <.empty_state :if={@spaces == []} id="spaces-empty" icon="hero-folder" title="No spaces yet">
        Create one to group your deployments.
        <.link id="spaces-empty-create" phx-click="open_create">New space</.link>
      </.empty_state>

      <.item_list :if={@spaces != []} id="spaces-list">
        <.space_row
          :for={space <- @spaces}
          space={space}
          deployments={Map.get(@by_space, space.id, [])}
        />
      </.item_list>

      <.dialog
        :if={@show_create}
        id="new-space-dialog"
        icon="hero-folder-plus"
        title="New space"
        on_cancel="close_create"
      >
        <.form
          for={@space_form}
          id="new-space-form"
          phx-change="validate_space"
          phx-submit="save_space"
        >
          <.input field={@space_form[:name]} type="text" label="Name" placeholder="Media" />
          <.input field={@space_form[:slug]} type="text" label="Slug" placeholder="media" />
        </.form>
        <:actions>
          <button id="new-space-cancel" type="button" class="hl-btn" phx-click="close_create">
            Cancel
          </button>
          <button
            id="new-space-submit"
            type="submit"
            form="new-space-form"
            class="hl-btn hl-btn-primary"
          >
            Create space
          </button>
        </:actions>
      </.dialog>
    </Layouts.app>
    """
  end

  attr :space, Tenant, required: true
  attr :deployments, :list, required: true

  defp space_row(assigns) do
    {tone, word, icon} = row_state(assigns.space, assigns.deployments)

    assigns =
      assign(assigns,
        tone: tone,
        word: word,
        icon: icon,
        sub: row_sub(assigns.space, status_counts(assigns.deployments))
      )

    ~H"""
    <.list_item id={"space-#{@space.id}"} tone={@tone} status={@word} status_icon={@icon}>
      <:title><.link navigate={~p"/spaces/#{@space.id}"}>{@space.name}</.link></:title>
      <:sub :if={@sub != ""}><span id={"space-#{@space.id}-sub"}>{@sub}</span></:sub>
      <:mono>{@space.slug}</:mono>
      <:meta width="220px">
        {if @deployments == [], do: "No apps", else: count_of(length(@deployments), "app")}
      </:meta>
      <:actions>
        <.overflow_menu
          id={"space-#{@space.id}-menu"}
          label={"Actions for #{@space.name}"}
          menu_label={@space.name}
        >
          <:item
            id={"space-#{@space.id}-open"}
            icon="hero-folder-open-mini"
            on_click={JS.navigate(~p"/spaces/#{@space.id}")}
          >
            Open {@space.name}
          </:item>
          <:item
            :if={@deployments != []}
            id={"space-#{@space.id}-apps"}
            icon="hero-squares-2x2-mini"
            on_click={JS.navigate(~p"/apps?#{%{space: @space.id}}")}
          >
            Show its apps in Apps
          </:item>
        </.overflow_menu>
      </:actions>
    </.list_item>
    """
  end

  defp status_counts(deployments) do
    counts = Enum.frequencies_by(deployments, & &1.status)

    for status <- @count_order, Map.get(counts, status, 0) > 0 do
      {status, Map.fetch!(counts, status)}
    end
  end

  # A space that is not active says so; an active one takes the state of its apps.
  defp row_state(%Tenant{status: :active}, deployments) do
    statuses = MapSet.new(deployments, & &1.status)

    case Enum.find(@state_precedence, &MapSet.member?(statuses, &1)) do
      nil -> {"success", "Active", nil}
      status -> {item_tone(status), DeploymentComponents.format_status(status), item_icon(status)}
    end
  end

  defp row_state(%Tenant{status: status}, _deployments),
    do: {"faint", space_status(status), nil}

  defp row_sub(%Tenant{status: :active}, counts), do: counts_line(counts)

  defp row_sub(%Tenant{status: status}, counts) do
    [space_status(status), counts_line(counts)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" · ")
  end

  defp counts_line(counts) do
    Enum.map_join(counts, " · ", fn {status, count} ->
      "#{count} #{String.downcase(DeploymentComponents.format_status(status))}"
    end)
  end

  defp space_status(:suspended), do: "Suspended"
  defp space_status(:archived), do: "Archived"

  defp count_of(1, noun), do: "1 #{noun}"
  defp count_of(n, noun), do: "#{n} #{noun}s"

  defp item_tone(:running), do: "success"
  defp item_tone(:stopped), do: "faint"
  defp item_tone(:pending), do: "warning"
  defp item_tone(:deploying), do: "info"
  defp item_tone(status) when status in [:failed, :removing], do: "error"

  defp item_icon(:deploying), do: "hero-arrow-path-mini"
  defp item_icon(:removing), do: "hero-minus-circle-mini"
  defp item_icon(_status), do: nil
end
