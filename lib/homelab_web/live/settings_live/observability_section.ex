defmodule HomelabWeb.SettingsLive.ObservabilitySection do
  @moduledoc """
  The Observability section of Settings: what is reaching the stack, whether HIAB uses it,
  its apps, and unlinking it.

  `load/0` reads what is quick to read, and `collected/1` asks the daemon and the stack,
  which the page does in a task.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components, only: [status_pill: 1]
  import HomelabWeb.LocalTime

  alias Homelab.Observability
  alias Homelab.Observability.{Delivery, Stack, StackExport, StackLink, StackRoles, Stacks}
  alias Homelab.SelfRestart
  alias HomelabWeb.SettingsLive.LinkStack

  @signals [
    {:traces, "Traces", "Every request, query and job"},
    {:metrics, "Metrics", "Every 15 seconds"},
    {:logs, "Logs", "Warnings and errors"}
  ]

  @typedoc """
    * `stack` - the stack, or nil
    * `linkable?` - whether there is none, and a space has apps to make one of
    * `env?` - whether the environment says where HIAB sends, over the stack
    * `signals` - see `Homelab.Observability.Delivery.signals/0`
    * `restart?` - whether HIAB sends somewhere else once it restarts
    * `restart` - what `Homelab.SelfRestart.check/0` says
    * `failure` - why HIAB could not start sending to the stack, or nil
  """
  @type state :: map()

  @spec load() :: state()
  def load do
    stack =
      case Stacks.get() do
        %Stack{members: [_ | _]} = stack -> stack
        _ -> nil
      end

    %{
      stack: stack,
      linkable?: is_nil(stack) and StackLink.spaces() != [],
      env?: Observability.enabled?(Observability.config_from_env()),
      signals: Delivery.signals(),
      restart?: Stacks.next_config(stack) != Observability.current(),
      restart: SelfRestart.check(),
      failure: StackExport.failure()
    }
  end

  @doc """
  What the stack collects from the apps, and why a signal HIAB fails to send is not taken.
  """
  @spec collected(Stack.t()) :: map()
  def collected(stack) do
    sent = Stacks.endpoints(stack)

    failing =
      for {signal, %{status: :failing, url: url}} <- Delivery.signals(),
          sent[signal] == url,
          do: signal

    stack
    |> Delivery.on_network()
    |> read(stack, failing)
    |> Map.put(:coverage, Delivery.log_coverage())
  end

  defp read(:ok, stack, failing) do
    %{
      log_line: Delivery.newest_log_line(stack),
      sample: Delivery.newest_container_sample(stack),
      failing: Map.new(failing, &{&1, Delivery.unreachable(stack, &1)})
    }
  end

  defp read({:error, reason} = error, _stack, failing),
    do: %{log_line: error, sample: error, failing: Map.new(failing, &{&1, reason})}

  attr :state, :map, required: true, doc: "what `load/0` returned"
  attr :collected, :map, default: nil, doc: "what `collected/1` returned, nil until it has"
  attr :enabled, :boolean, required: true, doc: "the switch as the form shows it"
  attr :restarting?, :boolean, required: true
  attr :confirm_unlink?, :boolean, required: true
  attr :link, :map, default: nil, doc: "the state of the open `LinkStack` dialog"

  def section(assigns) do
    assigns = assign(assigns, stack: assigns.state.stack, signals: @signals)

    ~H"""
    <div id="observability-section" class="hl-settings">
      <.destination_notice state={@state} restarting?={@restarting?} />

      <.empty_state
        :if={is_nil(@stack)}
        id="observability-empty"
        icon="hero-chart-bar"
        title="No observability stack"
      >
        It stores HIAB's metrics, logs and traces and those of every app, with alerts and Grafana.
        <.link id="observability-install" navigate={~p"/catalog?install=observability"}>
          Install one
        </.link>
        <span :if={@state.linkable?}>
          or <.link id="observability-link" phx-click="open_stack_link">link the apps you already run</.link>.
        </span>
      </.empty_state>
      <LinkStack.dialogs :if={@link} state={@link} changing?={@stack != nil} />

      <div :if={@stack || sending?(@state)}>
        <.section_heading id="observability-delivery" title="Delivery">
          <:actions>
            <span :if={@stack} class="hl-subtle">
              Stack in
              <.link navigate={~p"/spaces/#{@stack.tenant_id}"} class="text-primary-text">
                {@stack.tenant.name}
              </.link>
            </span>
          </:actions>
        </.section_heading>
        <.item_list id="observability-delivery-list">
          <.list_head title="From HIAB" sub="OpenTelemetry" />
          <.signal_row
            :for={{signal, label, what} <- @signals}
            signal={signal}
            label={label}
            what={what}
            delivery={@state.signals[signal]}
            member={destination(@state, signal)}
            reason={@collected && @collected.failing[signal]}
          />
          <%= if @stack && @stack.enabled do %>
            <.list_head title="From your apps" />
            <.log_row collected={@collected} member={member(@stack, :log_collector)} />
            <.sample_row collected={@collected} member={member(@stack, :containers)} />
            <.list_head title="Provisioned by HIAB" sub="Rewritten when HIAB starts" />
            <.config_row stack={@stack} role={:rules} title="Alert rules" sub="For HIAB, in vmalert" />
            <.config_row
              stack={@stack}
              role={:dashboards}
              title="Grafana data sources"
              sub="Metrics, logs and traces"
            />
          <% end %>
        </.item_list>
      </div>

      <.stack_settings :if={@stack} stack={@stack} enabled={@enabled} env?={@state.env?} />
      <.members :if={@stack} stack={@stack} />

      <.settings_group :if={@stack} id="observability-danger" title="Danger" danger>
        <.setting_row
          id="observability-unlink-row"
          label="Unlink the stack"
          help={"#{unlinking(@state)} The stack's apps and their data stay."}
        >
          <button
            id="observability-unlink"
            type="button"
            phx-click="ask_unlink_stack"
            disabled={busy?(@state) or @restarting?}
            class="hl-btn hl-btn-sm hl-btn-danger"
          >
            Unlink stack
          </button>
        </.setting_row>
      </.settings_group>

      <.dialog
        :if={@confirm_unlink? && @stack}
        id="unlink-stack-dialog"
        icon="hero-link-slash"
        title="Unlink the observability stack?"
        sub={"#{length(@stack.members)} apps and their data stay in #{@stack.tenant.name}."}
        on_cancel="cancel_unlink_stack"
      >
        <p class="hl-muted">
          {unlinking(@state)} You can link the stack again here.
        </p>
        <:actions>
          <button
            id="unlink-stack-cancel"
            type="button"
            class="hl-btn"
            phx-click="cancel_unlink_stack"
          >
            Keep it
          </button>
          <button
            id="unlink-stack-confirm"
            type="button"
            class="hl-btn hl-btn-confirm"
            phx-click="unlink_stack"
            phx-disable-with="Unlinking…"
          >
            Unlink stack
          </button>
        </:actions>
      </.dialog>
    </div>
    """
  end

  # -- where HIAB sends --

  attr :state, :map, required: true
  attr :restarting?, :boolean, required: true

  defp destination_notice(%{state: %{env?: true, restart?: false}} = assigns) do
    ~H"""
    <.notice id="observability-env" tone="info" title="HIAB sends where its environment says">
      An <span class="hl-mono">OTEL_EXPORTER_OTLP_*</span>
      variable is set on its container, and is used instead of a stack.
    </.notice>
    """
  end

  defp destination_notice(%{state: %{restart?: true}} = assigns) do
    assigns = assign(assigns, words(assigns.state))

    ~H"""
    <div class="flex flex-col gap-3">
      <.notice id="observability-restart" tone={@tone} title={@title}>
        {@text}
        <span :if={busy?(@state)} id="observability-restart-busy" class="block">
          {restart_refusal(@state)}
        </span>
      </.notice>
      <div :if={@state.restart != {:error, :not_in_a_container}}>
        <button
          id="observability-restart-button"
          type="button"
          phx-click="restart_hiab"
          disabled={busy?(@state) or @restarting?}
          class="hl-btn hl-btn-sm hl-btn-secondary"
        >
          {if @restarting?, do: "Restarting…", else: "Restart HIAB"}
        </button>
      </div>
    </div>
    """
  end

  defp destination_notice(assigns), do: ~H""

  defp words(%{restart: {:error, :not_in_a_container}} = state) do
    if uses_stack?(state) do
      %{
        tone: "warning",
        title: "HIAB cannot send to the stack",
        text: "HIAB does not run in a container, so it cannot join the stack's network."
      }
    else
      %{
        tone: "info",
        title: "HIAB still sends to the stack",
        text: "It stops when you restart it."
      }
    end
  end

  defp words(%{failure: failure} = state) when is_binary(failure) do
    if uses_stack?(state) do
      %{
        tone: "error",
        title: "HIAB could not start sending to the stack",
        text: "#{failure} HIAB tries again when it restarts."
      }
    else
      words(%{state | failure: nil})
    end
  end

  defp words(state) do
    cond do
      not uses_stack?(state) ->
        %{
          tone: "info",
          title: "HIAB still sends to the stack",
          text: "It stops when it restarts. Your apps keep running."
        }

      sending?(state) ->
        %{
          tone: "info",
          title: "The stack's apps have changed since HIAB started",
          text: "HIAB sends to the ones there are now after a restart. Your apps keep running."
        }

      true ->
        %{
          tone: "info",
          title: "HIAB starts sending to the stack after a restart",
          text: "Your apps keep running while it restarts."
        }
    end
  end

  defp uses_stack?(%{env?: env?, stack: stack}),
    do: env? or match?(%Stack{enabled: true}, stack)

  defp busy?(%{restart: {:error, {:busy, _}}}), do: true
  defp busy?(_state), do: false

  # HIAB restarts only to stop sending to the stack.
  defp unlinking(state) do
    cond do
      Stacks.next_config(nil) == Observability.current() ->
        "HIAB takes its alert rules out of vmalert."

      state.restart == {:error, :not_in_a_container} ->
        "HIAB takes its alert rules out of vmalert, and stops sending when you restart it."

      true ->
        "HIAB stops sending, takes its alert rules out of vmalert and restarts."
    end
  end

  defp restart_refusal(%{restart: {:error, reason}}), do: SelfRestart.describe(reason)

  defp sending?(%{signals: signals}), do: Enum.any?(Map.values(signals), & &1.url)

  # -- HIAB's signals --

  attr :signal, :atom, required: true
  attr :label, :string, required: true
  attr :what, :string, required: true
  attr :delivery, :map, required: true
  attr :member, :map, default: nil, doc: "the stack's app it goes to"
  attr :reason, :string, default: nil

  defp signal_row(assigns) do
    assigns = assign(assigns, signal_status(assigns.delivery))

    ~H"""
    <.list_item id={"observability-#{@signal}"} tone={@tone} status={@status}>
      <:title>{@label}</:title>
      <:sub>
        {if @member || @delivery.url, do: "#{@what}, to", else: @what}
        <span :if={@member}>{@member.deployment.app_template.name}</span>
        <span :if={@delivery.url && is_nil(@member)} class="hl-mono">{@delivery.url}</span>
        <span :if={@delivery.status == :failing && @reason} class="hl-ink-error">· {@reason}</span>
      </:sub>
      <:meta>
        <%= case @delivery do %>
          <% %{url: nil} -> %>
            Not sent
          <% %{status: :failing} -> %>
            Failing since
            <.local_time
              id={"observability-#{@signal}-since"}
              at={@delivery.failing_since}
              format="short"
            />
          <% %{last_sent_at: nil} -> %>
            None sent since HIAB started
          <% %{last_sent_at: at} -> %>
            Last sent {ago(at)}
        <% end %>
      </:meta>
      <:actions>
        <.member_menu :if={@member} id={"observability-#{@signal}-menu"} member={@member} />
      </:actions>
    </.list_item>
    """
  end

  defp signal_status(%{url: nil}), do: %{tone: "faint", status: "Off"}
  defp signal_status(%{status: :ok}), do: %{tone: "success", status: "Sending"}
  defp signal_status(%{status: :failing}), do: %{tone: "error", status: "Failing"}
  defp signal_status(%{status: nil}), do: %{tone: "faint", status: "Nothing sent yet"}

  # The stack's app a signal goes to, or nil when it goes somewhere else.
  defp destination(%{stack: nil}, _signal), do: nil

  defp destination(%{stack: stack, signals: signals}, signal) do
    {role, _path} = StackRoles.ingest(signal)
    url = signals[signal].url
    if is_nil(url) or url == Stacks.endpoints(stack)[signal], do: member(stack, role)
  end

  # -- what the stack collects --

  attr :collected, :map, default: nil
  attr :member, :map, default: nil

  defp log_row(assigns) do
    assigns = assign(assigns, newest_status(assigns.collected && assigns.collected.log_line))

    ~H"""
    <.list_item id="observability-app-logs" tone={@tone} status={@status}>
      <:title>App logs</:title>
      <:sub>{if @collected, do: coverage(@collected.coverage), else: "Read by vlagent"}</:sub>
      <:meta><.newest what="line" newest={@collected && @collected.log_line} /></:meta>
      <:actions>
        <.member_menu :if={@member} id="observability-app-logs-menu" member={@member} />
      </:actions>
    </.list_item>
    """
  end

  attr :collected, :map, default: nil
  attr :member, :map, default: nil

  defp sample_row(assigns) do
    assigns = assign(assigns, newest_status(assigns.collected && assigns.collected.sample))

    ~H"""
    <.list_item id="observability-container-metrics" tone={@tone} status={@status}>
      <:title>Container metrics</:title>
      <:sub>CPU, memory, network and disk of every container, read by cAdvisor</:sub>
      <:meta><.newest what="sample" newest={@collected && @collected.sample} /></:meta>
      <:actions>
        <.member_menu :if={@member} id="observability-container-metrics-menu" member={@member} />
      </:actions>
    </.list_item>
    """
  end

  defp newest_status({:ok, %DateTime{}}), do: %{tone: "success", status: "Arriving"}
  defp newest_status({:ok, nil}), do: %{tone: "faint", status: "None in the last hour"}
  defp newest_status({:error, _}), do: %{tone: "warning", status: "Unknown"}
  defp newest_status(nil), do: %{tone: "faint", status: "Checking"}

  attr :what, :string, required: true
  attr :newest, :any, default: nil

  defp newest(assigns) do
    ~H"""
    <%= case @newest do %>
      <% nil -> %>
        Checking…
      <% {:ok, nil} -> %>
        No {@what} in the last hour
      <% {:ok, at} -> %>
        Newest {@what} {ago(at)}
      <% {:error, reason} -> %>
        {reason}
    <% end %>
    """
  end

  defp coverage({:ok, %{running: running, collected: collected}}) do
    apps = "#{collected} of #{running} apps, read by vlagent"

    case running - collected do
      0 -> apps
      1 -> apps <> " · 1 app joins on its next deploy"
      n -> apps <> " · #{n} apps join on their next deploy"
    end
  end

  defp coverage({:error, _reason}),
    do: "Read by vlagent · Docker did not say which apps are collected"

  # -- what HIAB writes --

  attr :stack, :map, required: true
  attr :role, :atom, required: true
  attr :title, :string, required: true
  attr :sub, :string, required: true

  defp config_row(assigns) do
    member = member(assigns.stack, assigns.role)
    assigns = assign(assigns, [member: member] ++ config_status(assigns.stack, member))

    ~H"""
    <.list_item id={"observability-config-#{@role}"} tone={@tone} status={@status}>
      <:title>{@title}</:title>
      <:sub>{@sub}</:sub>
      <:meta>
        <%= if @member && @tone == "success" do %>
          Written
          <.local_time
            id={"observability-config-#{@role}-written"}
            at={@member.updated_at}
            format="short"
          />
        <% else %>
          {@status}
        <% end %>
      </:meta>
      <:actions>
        <.member_menu :if={@member} id={"observability-config-#{@role}-menu"} member={@member} />
      </:actions>
    </.list_item>
    """
  end

  defp config_status(_stack, nil), do: [tone: "faint", status: "Its app was deleted"]

  defp config_status(stack, %{role: role} = member) do
    cond do
      role == :rules and not rules_in?(stack) ->
        [tone: "faint", status: "Left out until HIAB sends to the stack"]

      Stacks.config_current?(stack, member) ->
        [tone: "success", status: "Written"]

      true ->
        [tone: "warning", status: "Out of date until HIAB restarts"]
    end
  end

  defp rules_in?(stack) do
    sent = Observability.current()

    Enum.any?([:metrics, :logs], fn signal ->
      is_binary(sent[signal]) and sent[signal] == Stacks.endpoints(stack)[signal]
    end)
  end

  # -- the stack --

  attr :stack, :map, required: true
  attr :enabled, :boolean, required: true
  attr :env?, :boolean, required: true

  defp stack_settings(assigns) do
    grafana = member(assigns.stack, :dashboards)

    assigns =
      assign(assigns,
        grafana: grafana,
        made_grafana?: grafana != nil and Stacks.own?(grafana.deployment),
        made:
          if(Enum.all?(assigns.stack.members, &Stacks.own?(&1.deployment)),
            do: "Installed",
            else: "Linked"
          )
      )

    ~H"""
    <.form
      for={%{}}
      id="settings-form"
      phx-change="settings_change"
      phx-submit="save_settings"
    >
      <.settings_group id="observability-stack" title="Stack">
        <.setting_row
          id="observability-enabled-row"
          label="Send to the stack"
          help={
            "HIAB's traces, metrics and warnings, every app's logs, and HIAB's alert rules. " <>
              "The stack's apps keep running while this is off."
          }
        >
          <.form_switch
            id="observability-enabled"
            name="observability[enabled]"
            checked={@enabled}
            label="Send to the stack"
          />
        </.setting_row>
        <.setting_row
          id="observability-space-row"
          label="Space"
          help="Change which app does what, or use the apps of another space."
        >
          <.link navigate={~p"/spaces/#{@stack.tenant_id}"} class="text-primary-text">
            {@stack.tenant.name}
          </.link>
          <button
            id="observability-change"
            type="button"
            class="hl-btn hl-btn-sm hl-btn-secondary"
            phx-click="open_stack_link"
          >
            Change stack
          </button>
          <:note>
            {@made}
            <.local_time id="observability-installed" at={@stack.inserted_at} format="short" />
            <span :if={@stack.linked_by}>by {@stack.linked_by.name || @stack.linked_by.email}</span>
          </:note>
        </.setting_row>
        <.setting_row
          :if={@grafana}
          id="observability-grafana-row"
          label="Grafana"
          help={
            if(@made_grafana?,
              do: "Sign in as admin. The password is GF_SECURITY_ADMIN_PASSWORD in its environment.",
              else: "Sign in as you did before it was linked."
            )
          }
        >
          <a
            :if={@grafana.deployment.domain}
            id="observability-grafana"
            href={"https://#{@grafana.deployment.domain}"}
            target="_blank"
            rel="noopener"
            class="hl-mono text-primary-text"
          >
            {@grafana.deployment.domain}
          </a>
          <span :if={is_nil(@grafana.deployment.domain)} class="hl-subtle">No address</span>
          <:note :if={@made_grafana?}>
            <.link
              id="observability-grafana-password"
              navigate={~p"/deployments/#{@grafana.deployment_id}?tab=environment"}
            >
              Open its environment
            </.link>
          </:note>
        </.setting_row>
      </.settings_group>
    </.form>
    """
  end

  attr :stack, :map, required: true

  defp members(assigns) do
    assigns =
      assign(
        assigns,
        :members,
        Enum.sort_by(assigns.stack.members, fn m ->
          Enum.find_index(StackRoles.all(), &(&1 == m.role))
        end)
      )

    ~H"""
    <div>
      <.section_heading
        id="observability-members-heading"
        title={"#{length(@members)} #{if length(@members) == 1, do: "app", else: "apps"} in #{@stack.tenant.name}"}
      />
      <.item_list id="observability-members">
        <.list_item :for={m <- @members} id={"observability-member-#{m.role}"}>
          <:title>
            <.link navigate={~p"/deployments/#{m.deployment_id}"}>
              {m.deployment.app_template.name}
            </.link>
          </:title>
          <:sub>
            <span class="hl-mono">{m.deployment.app_template.slug}</span>
            · {StackRoles.template(m.role).description}
            <span :if={m.deployment.status == :failed && m.deployment.error_message}>
              · {m.deployment.error_message}
            </span>
          </:sub>
          <:meta><.status_pill status={m.deployment.status} /></:meta>
          <:actions>
            <.member_menu id={"observability-member-#{m.role}-menu"} member={m} />
          </:actions>
        </.list_item>
      </.item_list>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :member, :map, required: true

  defp member_menu(assigns) do
    ~H"""
    <.overflow_menu id={@id} label={"Actions for #{@member.deployment.app_template.name}"}>
      <:item
        icon="hero-arrow-top-right-on-square"
        on_click={JS.navigate(~p"/deployments/#{@member.deployment_id}")}
      >
        Open {@member.deployment.app_template.name}
      </:item>
      <:item
        icon="hero-document-text"
        on_click={JS.navigate(~p"/deployments/#{@member.deployment_id}?tab=logs")}
      >
        View its logs
      </:item>
    </.overflow_menu>
    """
  end

  defp member(stack, role), do: Enum.find(stack.members, &(&1.role == role))

  defp ago(at) do
    case max(DateTime.diff(DateTime.utc_now(), at), 0) do
      s when s < 60 -> "#{s} s ago"
      s when s < 3600 -> "#{div(s, 60)} min ago"
      s when s < 86_400 -> "#{div(s, 3600)} h ago"
      s -> "#{div(s, 86_400)} d ago"
    end
  end
end
