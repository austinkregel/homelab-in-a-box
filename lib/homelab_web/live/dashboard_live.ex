defmodule HomelabWeb.DashboardLive do
  use HomelabWeb, :live_view

  alias Homelab.Tenants
  alias Homelab.Tenants.Tenant
  alias Homelab.Deployments
  alias Homelab.Deployments.Access
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Accounts
  alias Homelab.Catalog
  alias Homelab.System.TraefikMetrics
  alias Homelab.Telemetry
  alias Homelab.Services.ActivityLog
  alias Homelab.Services.MetricsCollector
  alias HomelabWeb.DeploymentLive.Components, as: DeploymentComponents

  # Trend window for the host charts: seeded from persisted samples on mount, then
  # appended live from the "metrics:update" broadcast and trimmed to the same window.
  @series_window_minutes 30

  # The order the header states its deployment counts in.
  @count_order [:running, :failed, :removing, :pending, :deploying, :stopped]

  # The create-space dialog's events, refused to a member however they arrive.
  @create_space_events ~w(open_create_space validate_space save_space generate_slug)

  # Plot geometry of a host chart in viewBox units, taken from the board: the chart in
  # a third-width metric card.
  @chart %{width: 340, height: 96, left: 34, top: 8, bottom: 88}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      :timer.send_interval(5000, self(), :refresh)
      Phoenix.PubSub.subscribe(Homelab.PubSub, "metrics:update")
      Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())
    end

    socket =
      socket
      |> assign(:page_title, "Dashboard")
      # Members can open the Dashboard; the pages it links to for changing things, and
      # creating a space, are for administrators, by the predicate the router's
      # RequireAdmin uses.
      |> assign(:admin?, Accounts.admin?(socket.assigns.current_user))
      |> assign(:show_create_space, false)
      |> assign(:space_form, to_form(Tenants.change_tenant(%Tenant{})))
      |> assign(:metrics, nil)
      |> assign(:activity_events, ActivityLog.recent(15))
      |> assign(:cpu_series, [])
      |> assign(:mem_series, [])
      |> assign(:disk_series, [])
      |> assign(:disk_mount, nil)
      |> assign(:series_error, nil)
      |> load_dashboard_data()
      |> load_metrics()
      |> load_metric_series()

    {:ok, socket}
  end

  @impl true
  def handle_info(:refresh, socket) do
    {:noreply,
     socket
     |> load_dashboard_data()}
  end

  # The broadcast comes from the collector, so it is answering.
  def handle_info({:metrics, metrics}, socket) do
    {:noreply, socket |> assign(metrics: metrics, collector_error: nil) |> append_series(metrics)}
  end

  def handle_info({:metrics_update, metrics}, socket) do
    {:noreply, socket |> assign(metrics: metrics, collector_error: nil) |> append_series(metrics)}
  end

  def handle_info({:activity_event, event}, socket) do
    events = [event | socket.assigns.activity_events] |> Enum.take(15)
    {:noreply, assign(socket, :activity_events, events)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event(event, _params, %{assigns: %{admin?: false}} = socket)
      when event in @create_space_events do
    {:noreply, put_flash(socket, :error, "Only an administrator can create a space.")}
  end

  def handle_event("open_create_space", _params, socket) do
    form = to_form(Tenants.change_tenant(%Tenant{}))

    {:noreply,
     socket
     |> assign(:show_create_space, true)
     |> assign(:space_form, form)}
  end

  def handle_event("close_create_space", _params, socket) do
    {:noreply, assign(socket, :show_create_space, false)}
  end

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
      {:ok, _tenant} ->
        {:noreply,
         socket
         |> assign(:show_create_space, false)
         |> put_flash(:info, "Space created successfully!")
         |> load_dashboard_data()}

      {:error, changeset} ->
        {:noreply, assign(socket, :space_form, to_form(changeset))}
    end
  end

  def handle_event("navigate_deployment", %{"id" => id}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/deployments/#{id}")}
  end

  def handle_event("generate_slug", %{"value" => name}, socket) do
    slug = slugify(name)
    params = %{"name" => name, "slug" => slug}

    form =
      %Tenant{}
      |> Tenants.change_tenant(params)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, :space_form, form)}
  end

  defp load_dashboard_data(socket) do
    tenants = Tenants.list_tenants()
    deployments = Deployments.list_deployments()
    templates = Catalog.list_app_templates()

    deployment_counts =
      Enum.group_by(deployments, & &1.status)
      |> Map.new(fn {status, deps} -> {status, length(deps)} end)

    socket
    |> assign(:tenants, tenants)
    |> assign(:sidebar_tenants, Enum.filter(tenants, &(&1.status == :active)))
    |> assign(:deployments, deployments)
    |> assign(:failed_deployments, Enum.filter(deployments, &(&1.status == :failed)))
    |> assign(:apps_per_space, Enum.frequencies_by(deployments, & &1.tenant_id))
    |> assign(:templates_count, length(templates))
    |> assign(:deployment_counts, deployment_counts)
    |> assign(:total_deployments, length(deployments))
  end

  # `metrics` is nil both before the collector's first poll and when the collector
  # could not answer; `collector_error` says which.
  defp load_metrics(socket) do
    case MetricsCollector.fetch_latest() do
      {:ok, metrics} ->
        assign(socket, metrics: metrics, collector_error: nil)

      {:error, reason} ->
        assign(socket, metrics: nil, collector_error: MetricsCollector.error_message(reason))
    end
  end

  # Seeds the three host charts with every persisted sample in the window. Disk tracks
  # the busiest mount at load time (stored in :disk_mount so live appends stay on the
  # same series).
  #
  # A failed read leaves no chart that can be trusted, so the page shows the database's
  # error in their place, and the next snapshot reads them again.
  defp load_metric_series(socket) do
    mount = busiest_mount(socket.assigns.metrics)
    opts = [minutes: @series_window_minutes]

    disk =
      if mount,
        do:
          Telemetry.series(
            [source: "host", subject: "disk:" <> mount, metric: "disk_percent"] ++ opts
          ),
        else: []

    socket
    |> assign(:cpu_series, Telemetry.host_series("cpu_percent", opts))
    |> assign(:mem_series, Telemetry.host_series("memory_percent", opts))
    |> assign(:disk_series, disk)
    |> assign(:disk_mount, mount)
    |> assign(:series_error, nil)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      assign(socket,
        cpu_series: [],
        mem_series: [],
        disk_series: [],
        disk_mount: nil,
        series_error: Exception.message(error)
      )
  end

  # Appends the latest broadcast values to the in-memory chart series, stamped with the
  # time they arrived, and drops points that have left the window. The first tick that
  # carries disk data (when we had none at mount) re-seeds from the DB so the chart
  # starts with history rather than a single point, and so does every tick after a
  # failed read.
  defp append_series(socket, metrics) do
    if socket.assigns.series_error ||
         (is_nil(socket.assigns.disk_mount) and not is_nil(busiest_mount(metrics))) do
      load_metric_series(socket)
    else
      now = DateTime.utc_now()

      socket
      |> assign(
        :cpu_series,
        push_point(socket.assigns.cpu_series, num(metrics[:cpu_percent]), now)
      )
      |> assign(
        :mem_series,
        push_point(socket.assigns.mem_series, num(metrics[:memory_percent]), now)
      )
      |> assign(
        :disk_series,
        push_point(
          socket.assigns.disk_series,
          mount_percent(metrics, socket.assigns.disk_mount),
          now
        )
      )
    end
  end

  defp push_point(series, nil, now), do: trim_to_window(series, now)

  defp push_point(series, value, now) do
    trim_to_window(series ++ [%{value: value, recorded_at: now}], now)
  end

  @doc """
  Drops the points of a chart series recorded before the host charts' window, which
  ends at `now`. Points are `%{value:, recorded_at:}`, oldest first.
  """
  def trim_to_window(series, %DateTime{} = now) do
    cutoff = DateTime.add(now, -@series_window_minutes * 60, :second)
    Enum.drop_while(series, &(DateTime.compare(&1.recorded_at, cutoff) == :lt))
  end

  # The mount under the most pressure — the one worth surfacing in the overview.
  defp busiest_mount(%{disk: disk}) when is_list(disk) and disk != [] do
    disk |> Enum.max_by(& &1.percent, fn -> nil end) |> then(&(&1 && &1.mount))
  end

  defp busiest_mount(_), do: nil

  defp mount_percent(%{disk: disk}, mount) when is_list(disk) and is_binary(mount) do
    case Enum.find(disk, &(&1.mount == mount)) do
      %{percent: p} -> num(p)
      _ -> nil
    end
  end

  defp mount_percent(_, _), do: nil

  defp num(v) when is_number(v), do: v
  defp num(_), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      page_title={@page_title}
      tenants={@sidebar_tenants}
      current_user={@current_user}
      notification_count={@notification_count}
      notifications={@notifications}
      system_status={@system_status}
    >
      <.page_header id="dashboard-header" title="Dashboard">
        <:fact>
          <span id="dashboard-count">{apps_in_spaces(@total_deployments, length(@tenants))}</span>
        </:fact>
        <:fact :for={{status, count} <- status_counts(@deployment_counts)}>
          <.state id={"dashboard-count-#{status}"} tone={state_tone(status)}>
            {count} {String.downcase(DeploymentComponents.format_status(status))}
          </.state>
        </:fact>
        <:actions>
          <.link id="dashboard-telemetry" navigate={~p"/telemetry"} class="hl-btn hl-btn-secondary">
            <.icon name="hero-signal" class="hl-icon size-4" />Telemetry
          </.link>
          <.link
            :if={@admin?}
            id="dashboard-deploy"
            navigate={~p"/deploy/new"}
            class="hl-btn hl-btn-primary hl-btn-lifted"
          >
            <.icon name="hero-plus" class="hl-icon size-4" />Deploy app
          </.link>
        </:actions>
      </.page_header>

      <section :if={@failed_deployments != []} id="dashboard-attention">
        <.section_heading id="dashboard-attention-heading" title="Needs attention">
          <:actions>
            <span id="dashboard-attention-count" class="hl-subtle">
              {app_count(length(@failed_deployments))}
            </span>
          </:actions>
        </.section_heading>
        <.item_list id="dashboard-attention-list">
          <.link_item
            :for={deployment <- @failed_deployments}
            id={"dashboard-attention-#{deployment.id}"}
            navigate={~p"/deployments/#{deployment.id}"}
            tone="error"
            status="Failed"
            icon="hero-x-circle-mini"
          >
            <:title>{deployment.app_template.name}</:title>
            <:sub :if={deployment.error_message not in [nil, ""]}>
              <span
                id={"dashboard-attention-#{deployment.id}-reason"}
                title={deployment.error_message}
              >
                {deployment.error_message}
              </span>
            </:sub>
            <:meta width="180px">{deployment.tenant.name}</:meta>
            <:trailing>
              <span class="hl-ink-faint inline-flex flex-none">
                <.icon name="hero-chevron-right" class="hl-icon size-4" />
              </span>
            </:trailing>
          </.link_item>
        </.item_list>
      </section>

      <.notice
        :if={@collector_error}
        id="dashboard-collector-error"
        tone="error"
        title="Could not get a snapshot from the metrics collector"
      >
        Host and traffic figures appear once it reports one.
        <:details>{@collector_error}</:details>
      </.notice>

      <%!-- Every host series is empty while there is an error, so no chart is drawn. --%>
      <.notice
        :if={@series_error}
        id="dashboard-series-error"
        tone="error"
        title="Could not read the metric history"
      >
        The host charts are read again with the collector's next snapshot.
        <:details>{@series_error}</:details>
      </.notice>

      <.notice
        :if={@metrics && @metrics[:history_error]}
        id="dashboard-history-error"
        tone="error"
        title="Could not save the latest snapshot to the metric history"
      >
        Snapshots that were not saved are left out of the host charts when the page is reloaded.
        <:details>{@metrics[:history_error]}</:details>
      </.notice>

      <section :if={@metrics && !@series_error} id="dashboard-host">
        <.section_heading id="dashboard-host-heading" title="Host">
          <:actions><span class="hl-subtle">Last 30 minutes</span></:actions>
        </.section_heading>
        <div class="grid grid-cols-1 items-start gap-4 md:grid-cols-3">
          <.percent_card
            id="dashboard-cpu"
            title="CPU"
            value={num(@metrics[:cpu_percent])}
            series={@cpu_series}
            stroke="primary-text"
            full_scale={false}
            foot_icon="hero-cpu-chip"
            foot={containers_line(@metrics)}
          />
          <.percent_card
            id="dashboard-memory"
            title="Memory"
            value={num(@metrics[:memory_percent])}
            series={@mem_series}
            stroke="info"
            full_scale={true}
            foot_icon="hero-server"
            foot={in_use_line(@metrics[:memory_used], @metrics[:memory_total])}
          />
          <%= if @disk_mount do %>
            <.percent_card
              id="dashboard-disk"
              title={"Disk #{@disk_mount}"}
              value={mount_percent(@metrics, @disk_mount)}
              series={@disk_series}
              stroke="info"
              full_scale={true}
              foot_icon="hero-circle-stack"
              foot={disk_line(@metrics, @disk_mount)}
            />
          <% else %>
            <.metric_card id="dashboard-disk" title="Disk">
              <:chart>
                <p id="dashboard-disk-none" class="hl-subtle py-8 text-center">No disk data</p>
              </:chart>
            </.metric_card>
          <% end %>
        </div>
      </section>

      <div class="grid grid-cols-1 items-start gap-4 lg:grid-cols-[minmax(0,2fr)_minmax(0,1fr)]">
        <section id="dashboard-deployments" class="min-w-0">
          <.section_heading id="dashboard-deployments-heading" title="Recent deployments">
            <:actions>
              <.link
                :if={@admin? and @deployments != []}
                id="dashboard-all-apps"
                navigate={~p"/apps"}
                class="hl-subtle text-ink-muted underline"
              >
                All {app_count(@total_deployments)}
              </.link>
            </:actions>
          </.section_heading>
          <.empty_state
            :if={@deployments == []}
            id="dashboard-deployments-empty"
            icon="hero-rocket-launch"
            title="No deployments yet"
          >
            Deploy your first app from the catalog and it will appear here.
            <.link :if={@admin?} id="dashboard-browse-catalog" navigate={~p"/catalog"}>
              Browse the catalog
            </.link>
          </.empty_state>
          <.item_list :if={@deployments != []} id="dashboard-deployments-list">
            <.list_item
              :for={deployment <- Enum.take(@deployments, 10)}
              id={"dashboard-deployment-#{deployment.id}"}
              tone={item_tone(deployment.status)}
              status={DeploymentComponents.format_status(deployment.status)}
              status_icon={item_icon(deployment.status)}
              phx-click="navigate_deployment"
              phx-value-id={deployment.id}
              style="cursor: pointer"
            >
              <:title>{deployment.app_template.name}</:title>
              <:sub>
                <span
                  :if={deployment.domain not in [nil, ""]}
                  id={"dashboard-deployment-#{deployment.id}-domain"}
                  class="hl-mono"
                >
                  {deployment.domain}
                </span>
                <span
                  :if={deployment.domain in [nil, ""]}
                  id={"dashboard-deployment-#{deployment.id}-reach"}
                >
                  {no_domain_label(deployment)}
                </span>
              </:sub>
              <:meta width="180px">{deployment.tenant.name}</:meta>
            </.list_item>
          </.item_list>
        </section>

        <section id="dashboard-spaces" class="min-w-0">
          <.section_heading id="dashboard-spaces-heading" title="Spaces">
            <:actions :if={@admin?}>
              <button
                id="dashboard-new-space"
                type="button"
                class="hl-btn hl-btn-sm hl-btn-secondary"
                phx-click="open_create_space"
              >
                <.icon name="hero-plus" class="hl-icon size-4" />New
              </button>
            </:actions>
          </.section_heading>
          <.empty_state
            :if={@tenants == []}
            id="dashboard-spaces-empty"
            icon="hero-folder-plus"
            title="No spaces yet"
          >
            Spaces group your deployments into isolated environments.
            <.link :if={@admin?} id="dashboard-first-space" phx-click="open_create_space">
              Create your first space
            </.link>
          </.empty_state>
          <.item_list :if={@tenants != []} id="dashboard-spaces-list">
            <.link_item
              :for={tenant <- @tenants}
              id={"dashboard-space-#{tenant.id}"}
              navigate={@admin? && ~p"/spaces/#{tenant.id}"}
              tone="faint"
              icon="hero-folder-solid"
            >
              <:title>{tenant.name}</:title>
              <:sub>
                {app_count(Map.get(@apps_per_space, tenant.id, 0))} ·
                <span class="hl-mono">{tenant.slug}</span>
              </:sub>
              <:trailing :if={tenant.status != :active}>
                <.pill id={"dashboard-space-#{tenant.id}-status"} tone={space_tone(tenant.status)}>
                  {space_status(tenant.status)}
                </.pill>
              </:trailing>
            </.link_item>
          </.item_list>
        </section>
      </div>

      <.traffic_overview metrics={@metrics} deployments={@deployments} />

      <section id="dashboard-activity">
        <.section_heading id="dashboard-activity-heading" title="Activity">
          <:actions>
            <div class="hl-row gap-4">
              <.state id="dashboard-activity-live" tone="success">Live</.state>
              <.link
                id="dashboard-all-activity"
                navigate={~p"/activity"}
                class="hl-subtle text-ink-muted underline"
              >
                All activity
              </.link>
            </div>
          </:actions>
        </.section_heading>
        <.empty_state
          :if={@activity_events == []}
          id="dashboard-activity-empty"
          icon="hero-bolt"
          title="No activity yet"
        >
          Events will appear here as the system operates.
        </.empty_state>
        <.item_list :if={@activity_events != []} id="dashboard-activity-list">
          <.list_item
            :for={{event, index} <- Enum.with_index(@activity_events)}
            id={"dashboard-activity-#{index}"}
            tone={activity_tone(event.level)}
            status={activity_status(event.level)}
            status_icon={activity_icon(event.level)}
          >
            <:title><span class="font-medium">{event.message}</span></:title>
            <:meta><span class="hl-caps">{event.source}</span></:meta>
            <:meta width="72px">{relative_time(event.timestamp)}</:meta>
          </.list_item>
        </.item_list>
      </section>

      <.dialog
        :if={@show_create_space}
        id="create-space-modal"
        icon="hero-folder-plus"
        title="Create a space"
        sub="Isolated environment for your apps"
        on_cancel="close_create_space"
      >
        <.form
          for={@space_form}
          id="create-space-form"
          phx-change="validate_space"
          phx-submit="save_space"
        >
          <.input
            field={@space_form[:name]}
            type="text"
            label="Name"
            placeholder="My Production Apps"
            phx-blur="generate_slug"
          />
          <.input
            field={@space_form[:slug]}
            type="text"
            label="Slug"
            placeholder="my-production-apps"
          />
          <p id="create-space-slug-help" class="hl-help text-xs">
            Lowercase letters, numbers, and hyphens only.
          </p>
        </.form>
        <:actions>
          <button
            id="create-space-cancel"
            type="button"
            class="hl-btn"
            phx-click="close_create_space"
          >
            Cancel
          </button>
          <.button
            id="create-space-submit"
            type="submit"
            form="create-space-form"
            label="Create space"
            class="hl-btn hl-btn-primary"
          />
        </:actions>
      </.dialog>
    </Layouts.app>
    """
  end

  # A list row that is a link as a whole, for rows that open the thing they name; a plain
  # row when `navigate` is false, for a viewer who may not open it.
  attr :id, :string, required: true
  attr :navigate, :any, required: true, doc: "the path the row opens, or false"
  attr :tone, :string, required: true
  attr :icon, :string, required: true
  attr :status, :string, default: nil, doc: "the state word; decorative icon when nil"
  slot :title, required: true
  slot :sub

  slot :meta do
    attr :width, :string
  end

  slot :trailing

  defp link_item(%{navigate: false} = assigns) do
    ~H"""
    <div id={@id} class="hl-item">
      <.item_content
        tone={@tone}
        icon={@icon}
        status={@status}
        title={@title}
        sub={@sub}
        meta={@meta}
        trailing={@trailing}
      />
    </div>
    """
  end

  defp link_item(assigns) do
    ~H"""
    <.link id={@id} navigate={@navigate} class="hl-item text-inherit no-underline">
      <.item_content
        tone={@tone}
        icon={@icon}
        status={@status}
        title={@title}
        sub={@sub}
        meta={@meta}
        trailing={@trailing}
      />
    </.link>
    """
  end

  attr :tone, :string, required: true
  attr :icon, :string, required: true
  attr :status, :string, required: true
  attr :title, :list, required: true
  attr :sub, :list, required: true
  attr :meta, :list, required: true
  attr :trailing, :list, required: true

  defp item_content(assigns) do
    ~H"""
    <span
      class={["hl-item-status", "hl-ink-#{@tone}"]}
      role={@status && "img"}
      aria-label={@status}
      aria-hidden={is_nil(@status) && "true"}
    >
      <.icon name={@icon} class="hl-icon size-5" />
    </span>
    <div class="hl-item-text">
      <div class="hl-item-title">{render_slot(@title)}</div>
      <div :if={@sub != []} class="hl-item-sub">{render_slot(@sub)}</div>
    </div>
    <div :for={meta <- @meta} class="hl-item-meta" style={meta[:width] && "width: #{meta[:width]}"}>
      {render_slot(meta)}
    </div>
    {render_slot(@trailing)}
    """
  end

  # A metric card for one percentage series: the newest reading, the window's max and
  # min, the trend as a line, and what was measured.
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :value, :any, required: true, doc: "the newest reading, or nil"
  attr :series, :list, required: true
  attr :stroke, :string, required: true, values: ~w(primary-text info)
  attr :full_scale, :boolean, required: true, doc: "plot 0–100% rather than fit the peak"
  attr :foot_icon, :string, required: true
  attr :foot, :string, default: nil

  defp percent_card(assigns) do
    values = Enum.map(assigns.series, & &1.value)

    assigns =
      assigns
      |> assign(:values, values)
      |> assign(:current, assigns.value && format_percent(assigns.value))

    ~H"""
    <.metric_card id={@id} title={@title} value={@current}>
      <:figure :if={@values != []} label="Max">{format_percent(Enum.max(@values))}</:figure>
      <:figure :if={@values != []} label="Min">{format_percent(Enum.min(@values))}</:figure>
      <:chart>
        <.line_chart
          id={"#{@id}-chart"}
          values={@values}
          stroke={@stroke}
          full_scale={@full_scale}
          label={"#{@title} over the last 30 minutes"}
        />
      </:chart>
      <:foot :if={@foot} icon={@foot_icon}>
        <span id={"#{@id}-foot"}>{@foot}</span>
      </:foot>
    </.metric_card>
    """
  end

  attr :id, :string, required: true
  attr :values, :list, required: true
  attr :stroke, :string, required: true
  attr :full_scale, :boolean, required: true
  attr :label, :string, required: true

  defp line_chart(%{values: []} = assigns) do
    ~H"""
    <p id={@id} class="hl-subtle py-8 text-center">No samples yet</p>
    """
  end

  defp line_chart(assigns) do
    %{values: values} = assigns
    g = @chart
    max = if assigns.full_scale, do: 100, else: values |> Enum.max() |> nice_max()
    n = length(values)

    points =
      values
      |> Enum.with_index()
      |> Enum.map(fn {value, index} ->
        x = if n == 1, do: g.width, else: g.left + index / (n - 1) * (g.width - g.left)
        {Float.round(x * 1.0, 1), y_of(value, max, g)}
      end)

    assigns =
      assigns
      |> assign(:g, g)
      |> assign(:ticks, Enum.map([0, max / 2, max], &{y_of(&1, max, g), "#{trim_number(&1)}%"}))
      |> assign(:path, "M" <> Enum.map_join(points, " L", fn {x, y} -> "#{x} #{y}" end))
      |> assign(:single, if(n == 1, do: List.first(points)))

    ~H"""
    <svg
      id={@id}
      width={@g.width}
      height={@g.height}
      viewBox={"0 0 #{@g.width} #{@g.height}"}
      role="img"
      aria-label={@label}
    >
      <%= for {y, label} <- @ticks do %>
        <line class="hl-gridline" x1={@g.left} x2={@g.width} y1={y} y2={y} />
        <text class="hl-axis" x={@g.left - 6} y={y + 4} text-anchor="end">{label}</text>
      <% end %>
      <path
        :if={!@single}
        d={@path}
        fill="none"
        style={"stroke: var(--#{@stroke})"}
        stroke-width="2"
        stroke-linejoin="round"
        stroke-linecap="round"
      />
      <circle
        :if={@single}
        cx={elem(@single, 0)}
        cy={elem(@single, 1)}
        r="3"
        style={"fill: var(--#{@stroke})"}
      />
    </svg>
    """
  end

  defp y_of(value, max, g), do: Float.round(g.bottom - value / max * (g.bottom - g.top), 1)

  # The smallest of 1, 2, 2.5 or 5 times a power of ten that holds the peak, so the
  # gridlines land on round numbers.
  defp nice_max(peak) when peak <= 0, do: 1

  defp nice_max(peak) do
    magnitude = :math.pow(10, Float.floor(:math.log10(peak)))
    step = Enum.find([1, 2, 2.5, 5, 10], &(&1 * magnitude >= peak))
    step * magnitude
  end

  defp trim_number(value) do
    rounded = Float.round(value * 1.0, 1)
    if rounded == Float.round(rounded), do: to_string(trunc(rounded)), else: to_string(rounded)
  end

  defp containers_line(%{docker: %{"Containers" => total, "ContainersRunning" => running}})
       when is_integer(total) and is_integer(running),
       do: "#{running} of #{total} containers running"

  defp containers_line(_metrics), do: nil

  defp in_use_line(used, total) when is_number(used) and is_number(total),
    do: "#{format_bytes(used)} of #{format_bytes(total)} in use"

  defp in_use_line(_used, _total), do: nil

  defp disk_line(%{disk: disk}, mount) when is_list(disk) do
    case Enum.find(disk, &(&1.mount == mount)) do
      %{used: used, total: total} -> in_use_line(used, total)
      _ -> nil
    end
  end

  defp disk_line(_metrics, _mount), do: nil

  defp status_counts(counts) do
    for status <- @count_order, Map.get(counts, status, 0) > 0 do
      {status, Map.fetch!(counts, status)}
    end
  end

  defp apps_in_spaces(apps, spaces),
    do: "#{app_count(apps)} in #{spaces} #{if spaces == 1, do: "space", else: "spaces"}"

  defp app_count(1), do: "1 app"
  defp app_count(n), do: "#{n} apps"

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

  defp item_icon(:pending), do: "hero-clock-mini"
  defp item_icon(:stopped), do: "hero-stop-mini"
  defp item_icon(:deploying), do: "hero-arrow-path-mini"
  defp item_icon(:removing), do: "hero-minus-circle-mini"
  defp item_icon(_status), do: nil

  # How a deployment without a domain is reached, from its effective exposure.
  defp no_domain_label(deployment) do
    case Access.effective_exposure(deployment) do
      :service -> "Internal only"
      :host -> "Host ports"
      :host_network -> "Host network"
      _proxied -> "No domain"
    end
  end

  defp space_tone(:suspended), do: "warning"
  defp space_tone(:archived), do: "neutral"

  defp space_status(:suspended), do: "Suspended"
  defp space_status(:archived), do: "Archived"

  defp activity_tone(:error), do: "error"
  defp activity_tone(:warn), do: "warning"
  defp activity_tone(_), do: "success"

  defp activity_status(:error), do: "Error"
  defp activity_status(:warn), do: "Warning"
  defp activity_status(_), do: "Info"

  defp activity_icon(:warn), do: "hero-exclamation-triangle-mini"
  defp activity_icon(_), do: nil

  defp relative_time(nil), do: "—"

  defp relative_time(%DateTime{} = dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 5 -> "just now"
      diff < 60 -> "#{diff}s ago"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86400 -> "#{div(diff, 3600)}h ago"
      true -> "#{div(diff, 86400)}d ago"
    end
  end

  defp relative_time(_), do: "—"

  attr :metrics, :any, required: true
  attr :deployments, :list, required: true

  # A snapshot whose scrape failed carries the reason under `:traefik_error` and no
  # `:traefik`, so the section says why instead of drawing a table.
  defp traffic_overview(assigns) do
    metrics = assigns.metrics || %{}
    traefik = Map.get(metrics, :traefik, %{})
    has_traffic = map_size(traefik) > 0

    rows =
      if has_traffic,
        do: deployment_traffic_rows(traefik, assigns.deployments) ++ [traffic_total(traefik)],
        else: []

    assigns =
      assigns
      |> assign(:has_traffic, has_traffic)
      |> assign(:traefik_error, Map.get(metrics, :traefik_error))
      |> assign(:rows, rows)

    ~H"""
    <section :if={@has_traffic || @traefik_error} id="dashboard-traffic">
      <.section_heading id="dashboard-traffic-heading" title="Traffic">
        <:actions><span class="hl-subtle">Since Traefik last restarted</span></:actions>
      </.section_heading>
      <.notice
        :if={@traefik_error}
        id="dashboard-traffic-error"
        tone="error"
        title="Could not read Traefik's metrics"
      >
        The traffic table is read again with the metrics collector's next snapshot.
        <:details>{TraefikMetrics.error_message(@traefik_error)}</:details>
      </.notice>
      <.table_well :if={@has_traffic} id="dashboard-traffic-rows" rows={@rows} row_id={& &1.id}>
        <:col :let={row} label="App">
          <div class={row.total? && "font-semibold"}>{row.name}</div>
          <div :if={row.domain} class="hl-mono hl-subtle">{row.domain}</div>
        </:col>
        <:col :let={row} label="Requests" num>
          <span class={row.total? && "font-semibold"}>{format_number(row.requests)}</span>
        </:col>
        <:col :let={row} label="In" num>
          <span class={row.total? && "font-semibold"}>{format_bytes(row.bytes_in)}</span>
        </:col>
        <:col :let={row} label="Out" num>
          <span class={row.total? && "font-semibold"}>{format_bytes(row.bytes_out)}</span>
        </:col>
        <:col :let={row} label="Errors" num>
          <span class={[row.total? && "font-semibold", row.errors > 0 && "text-error-text"]}>
            {format_number(row.errors)}
          </span>
        </:col>
      </.table_well>
    </section>
    """
  end

  # One row per deployment that Traefik has counted requests for, summed over every router
  # its labels define, matched the way its Traffic tab matches them.
  defp deployment_traffic_rows(traefik, deployments) do
    deployments
    |> Enum.map(fn d -> {d, deployment_stats(traefik, d)} end)
    |> Enum.filter(fn {_d, stats} -> stats.requests_total > 0 end)
    |> Enum.map(fn {d, stats} ->
      %{
        id: "dashboard-traffic-#{d.id}",
        total?: false,
        name: d.app_template.name,
        domain: d.domain,
        requests: stats.requests_total,
        bytes_in: stats.requests_bytes_total,
        bytes_out: stats.responses_bytes_total,
        errors: stats.error_count
      }
    end)
  end

  # The total sums every service Traefik meters, including routes that are not
  # deployments (such as this app's own), so it is not a total of the deployment rows.
  defp traffic_total(traefik) do
    summary =
      Enum.reduce(traefik, %{requests: 0, bytes_in: 0, bytes_out: 0, errors: 0}, fn {_svc, stats},
                                                                                    acc ->
        %{
          requests: acc.requests + (stats.requests_total || 0),
          bytes_in: acc.bytes_in + (stats.requests_bytes_total || 0),
          bytes_out: acc.bytes_out + (stats.responses_bytes_total || 0),
          errors: acc.errors + (stats.error_count || 0)
        }
      end)

    Map.merge(summary, %{
      id: "dashboard-traffic-total",
      total?: true,
      name: "All services",
      domain: nil
    })
  end

  defp deployment_stats(traefik, deployment) do
    deployment
    |> SpecBuilder.route_names()
    |> Enum.map(&TraefikMetrics.lookup(traefik, &1.name))
    |> TraefikMetrics.merge()
  end

  defp format_number(n) when is_number(n) and n >= 1_000_000,
    do: "#{Float.round(n / 1_000_000, 1)}M"

  defp format_number(n) when is_number(n) and n >= 1_000, do: "#{Float.round(n / 1_000, 1)}K"
  defp format_number(n) when is_number(n), do: to_string(n)
  defp format_number(_), do: "0"

  defp format_percent(n) when is_number(n), do: "#{Float.round(n * 1.0, 1)}%"

  defp format_bytes(bytes) when is_number(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 1)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 1)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 1)} KB"
      true -> "#{bytes} B"
    end
  end

  defp format_bytes(_), do: "—"

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9\s-]/, "")
    |> String.replace(~r/[\s]+/, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
  end
end
