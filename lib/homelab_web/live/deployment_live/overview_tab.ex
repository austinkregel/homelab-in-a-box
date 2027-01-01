defmodule HomelabWeb.DeploymentLive.OverviewTab do
  @moduledoc """
  The Overview tab of a deployment: its header with the lifecycle actions, why the last
  deploy stopped, the production-readiness checks that still need attention, and the
  container, network and resource facts as key–value cards.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components

  alias Homelab.Deployments
  alias Homelab.Deployments.Access
  alias HomelabWeb.DeploymentLifecycle
  alias Phoenix.LiveView.JS

  attr :admin?, :boolean,
    required: true,
    doc: "whether the viewer may start, stop, re-run or delete the deployment"

  attr :deployment, :map, required: true
  attr :driving_release, :any, required: true
  attr :step_subjects, :map, required: true
  attr :tls, :any, required: true
  attr :readiness, :list, required: true
  attr :resource_stats, :map, required: true

  attr :lifecycle_pending, :map,
    default: %{},
    doc: "the Start/Stop/Restart running per deployment id (`HomelabWeb.DeploymentLifecycle`)"

  attr :netns_donor, :any,
    default: nil,
    doc: "the deployment whose network this one routes through, with its template, or nil"

  def tab(assigns) do
    assigns =
      assign(assigns,
        donor_stop_reason:
          DeploymentLifecycle.donor_stop_reason(assigns.deployment, assigns.netns_donor),
        gaps: Enum.reject(assigns.readiness, &(&1.status == :pass)),
        failed_step: failed_step(assigns.driving_release),
        last_deploy_failed: last_deploy_failed?(assigns.driving_release, assigns.deployment),
        url: public_url(assigns.deployment),
        busy: DeploymentLifecycle.busy?(assigns.lifecycle_pending, assigns.deployment.id),
        start_label: action_label(assigns, :start, "Start"),
        stop_label: action_label(assigns, :stop, "Stop"),
        restart_label: action_label(assigns, :restart, "Restart")
      )

    ~H"""
    <div id="overview-tab" class="flex flex-col gap-6">
      <.page_header id="overview-header" title="Overview">
        <:fact :if={@driving_release}>
          Release <span class="hl-mono">#{@driving_release.id}</span>
          started {format_moment(@driving_release.inserted_at)}
        </:fact>
        <:fact :if={not can_redeploy?(@driving_release)}>
          <.state id="overview-release-progress" tone="info">
            {release_progress(@driving_release, @step_subjects)}
          </.state>
        </:fact>
        <:fact class="hl-mono">{Access.effective_image(@deployment)}</:fact>
        <:fact :if={@readiness != [] and @gaps == []}>
          <.state id="production-ready" tone="success">Production ready</.state>
        </:fact>
        <:actions>
          <div id="deployment-actions" class="hl-row flex-nowrap">
            <.link
              :if={@url}
              id="open-deployment"
              href={@url}
              target="_blank"
              rel="noopener noreferrer"
              class="hl-btn hl-btn-secondary"
            >
              <.icon name="hero-arrow-top-right-on-square-mini" class="hl-icon size-4" />Open
            </.link>
            <button
              :if={@admin? and @deployment.status in [:stopped, :failed]}
              id="start-deployment"
              type="button"
              phx-click="start"
              class="hl-btn hl-btn-secondary"
              disabled={@busy}
            >
              <.icon name="hero-play-mini" class="hl-icon size-4" />{@start_label}
            </button>
            <button
              :if={@admin? && @deployment.status == :running && @deployment.external_id}
              id="restart-deployment"
              type="button"
              phx-click="restart"
              class="hl-btn hl-btn-secondary"
              disabled={@busy}
            >
              <.icon name="hero-arrow-path-mini" class="hl-icon size-4" />{@restart_label}
            </button>
            <%!-- A member is offered only the certificate re-check, so with no domain there
                  is nothing for the menu to hold. --%>
            <.overflow_menu
              :if={@admin? or @tls != :no_domain}
              id="deployment-menu"
              label={"More actions for #{@deployment.app_template.name}"}
            >
              <:item
                :if={@admin? and @deployment.status == :running}
                id="stop-deployment"
                icon="hero-stop-mini"
                on_click="stop"
                disabled={@busy}
              >
                {@stop_label}
              </:item>
              <:item
                :if={@admin?}
                id="overview-redeploy"
                icon="hero-rocket-launch-mini"
                on_click="redeploy"
                disabled={not can_redeploy?(@driving_release)}
                data-confirm="Re-run the deployment steps for this stack from the start?"
              >
                <%= if can_redeploy?(@driving_release) do %>
                  Re-run deploy
                <% else %>
                  {release_progress(@driving_release, @step_subjects)}
                <% end %>
              </:item>
              <:item
                :if={@tls != :no_domain}
                id="recheck-tls"
                icon="hero-lock-closed-mini"
                on_click="recheck_tls"
              >
                Check certificate again
              </:item>
              <:item
                :if={@admin?}
                id="delete-deployment"
                icon="hero-trash-mini"
                danger
                on_click="delete"
                data-confirm="Are you sure you want to delete this deployment?"
              >
                Delete app…
              </:item>
            </.overflow_menu>
          </div>
        </:actions>
      </.page_header>

      <.notice
        :if={@deployment.status == :failed && @deployment.error_message}
        id="deployment-error"
        tone="error"
        title="Deployment failed"
      >
        The Logs tab has the container's last output; Start runs it again.
        <:details>{@deployment.error_message}</:details>
      </.notice>

      <.notice
        :if={@deployment.unguarded_at}
        id="deployment-unguarded"
        tone="error"
        title="Taken off Traefik"
      >
        {Deployments.unguarded_reason(@deployment)}
      </.notice>

      <.notice
        :if={@deployment.closed_by_id}
        id="deployment-address-closed"
        tone="error"
        title="Address closed"
      >
        {Deployments.closed_by_reason(@deployment.closed_by_id)}
      </.notice>

      <%!-- A donor that is not stopped offers no Start; this child's own Start runs it in
            the donor's network as it is now. --%>
      <.notice :if={@donor_stop_reason} id="donor-stopped" tone="info" title={@donor_stop_reason}>
        <%= if @netns_donor.status == :stopped do %>
          Starting <.donor_link donor={@netns_donor} /> starts it again.
        <% else %>
          Start routes it through <.donor_link donor={@netns_donor} /> again.
        <% end %>
      </.notice>

      <.notice
        :if={@last_deploy_failed}
        id="last-deploy-failed"
        tone="error"
        title="The last deploy failed"
      >
        <span class="hl-mono">{String.trim_trailing(@driving_release.error_message || "", ".")}</span>.
        The previous version is still running.
        <button
          id="last-deploy-failed-releases"
          type="button"
          phx-click="switch_tab"
          phx-value-tab="releases"
          class="font-medium text-[color:var(--primary-text)] cursor-pointer"
        >
          See the Releases tab
        </button>
      </.notice>

      <.notice
        :if={@failed_step && not @last_deploy_failed}
        id="release-failure"
        tone="error"
        title={"Deploy stopped at \"#{step_headline(@failed_step, @driving_release, @step_subjects)}\""}
      >
        See the Releases tab for every step, or use "Re-run deploy" to try again.
        <:details :if={@failed_step.reason_message}>{@failed_step.reason_message}</:details>
      </.notice>

      <.tls_notice tls={@tls} />

      <section :if={@gaps != []} id="readiness" class="flex flex-col gap-3">
        <.section_heading id="readiness-heading" title="Production readiness">
          <:actions>
            <span id="readiness-count" class="hl-subtle">
              {length(@readiness) - length(@gaps)} of {length(@readiness)} ready
            </span>
          </:actions>
        </.section_heading>
        <.item_list id="readiness-checklist">
          <.list_item
            :for={check <- @gaps}
            id={"readiness-#{check.key}"}
            tone="warning"
            status="Action needed"
          >
            <:title>{check.title}</:title>
            <:sub>{check.detail}</:sub>
            <:actions :if={@admin?}>
              <.overflow_menu
                id={"readiness-#{check.key}-menu"}
                label={"Actions for #{check.title}"}
              >
                <:item
                  :if={is_nil(check.fix_path)}
                  id={"readiness-fix-#{check.key}"}
                  icon="hero-adjustments-horizontal-mini"
                  on_click="switch_tab"
                  phx-value-tab={check.fix_tab}
                >
                  Fix in {String.capitalize(check.fix_tab)}
                </:item>
                <:item
                  :if={check.fix_path}
                  id={"readiness-fix-#{check.key}"}
                  icon="hero-cog-6-tooth-mini"
                  on_click={JS.navigate(check.fix_path)}
                >
                  Fix in Settings
                </:item>
              </.overflow_menu>
            </:actions>
          </.list_item>
        </.item_list>
      </section>

      <div class="grid grid-cols-1 lg:grid-cols-3 gap-4 items-start">
        <.kv_card id="overview-container" title="Container" icon="hero-cube">
          <.kv_row id="overview-image" icon="hero-cube" label="Image">
            <span class="flex items-center justify-end gap-2 min-w-0">
              <span class="hl-mono truncate" title={Access.effective_image(@deployment)}>
                {Access.effective_image(@deployment)}
              </span>
              <span :if={Access.image_overridden?(@deployment)} class="hl-tag">Pinned</span>
              <button
                id="overview-change-image"
                type="button"
                phx-click="switch_tab"
                phx-value-tab="settings"
                class="flex-none font-medium text-[color:var(--primary-text)] cursor-pointer"
              >
                Change
              </button>
            </span>
          </.kv_row>
          <.kv_row id="overview-state" icon="hero-signal" label="State">
            <.state tone={status_tone(@deployment.status)}>
              {format_status(@deployment.status)}
            </.state>
          </.kv_row>
          <.kv_row id="overview-restart-policy" icon="hero-arrow-path" label="Restart policy">
            <span class="hl-mono">{Access.effective_restart_policy(@deployment)}</span>
          </.kv_row>
          <.kv_row id="overview-memory-limit" icon="hero-cpu-chip" label="Memory limit">
            {memory_limit(@deployment)}
          </.kv_row>
          <.kv_row id="overview-container-id" icon="hero-cube" label="Container ID">
            <span :if={@deployment.external_id} class="hl-mono" title={@deployment.external_id}>
              {@deployment.external_id}
            </span>
            <span :if={!@deployment.external_id} class="hl-subtle">No container</span>
          </.kv_row>
          <.kv_row id="overview-created" icon="hero-calendar" label="Created">
            {Calendar.strftime(@deployment.inserted_at, "%b %-d, %Y")}
          </.kv_row>
        </.kv_card>

        <.kv_card
          id="overview-network"
          title="Network"
          icon="hero-globe-alt"
          aside={access_label(@deployment)}
        >
          <.kv_row :if={@deployment.domain} id="overview-route" icon="hero-globe-alt" label="Route">
            <span class="hl-mono">{@deployment.domain}</span>
            <span :if={@deployment.routed_port}>→ {@deployment.routed_port}</span>
          </.kv_row>
          <.kv_row
            :if={Access.proxy_mode?(@deployment)}
            id="overview-auth"
            icon="hero-lock-closed"
            label="Authentication"
          >
            {auth_label(@deployment)}
          </.kv_row>
          <.kv_row
            :if={@tls != :no_domain}
            id="overview-certificate"
            icon="hero-shield-check"
            label="Certificate"
          >
            <.certificate_state tls={@tls} />
          </.kv_row>
          <.kv_row
            :if={match?({:ok, _}, @tls)}
            id="overview-issuer"
            icon="hero-shield-check"
            label="Issuer"
          >
            {elem(@tls, 1).issuer}
          </.kv_row>
        </.kv_card>

        <.kv_card :if={@resource_stats} id="resource-usage" title="Resources" icon="hero-cpu-chip">
          <.kv_row id="resource-cpu" icon="hero-cpu-chip" label="CPU">
            {Float.round((@resource_stats.cpu_percent || 0) * 1.0, 1)}%
          </.kv_row>
          <.kv_row id="resource-memory" icon="hero-circle-stack" label="Memory">
            {memory_in_use(@resource_stats)}
          </.kv_row>
        </.kv_card>
      </div>
    </div>
    """
  end

  attr :donor, :map, required: true

  defp donor_link(assigns) do
    ~H"""
    <.link
      id="donor-stopped-donor"
      navigate={~p"/deployments/#{@donor.id}"}
      class="font-medium text-[color:var(--primary-text)]"
    >
      {@donor.app_template.name}
    </.link>
    """
  end

  # The certificate the domain is ACTUALLY serving, read from the live TLS handshake rather
  # than from Traefik's opinion — Traefik reports a router as "active" even while it serves
  # its self-signed default because ACME failed.
  attr :tls, :any, required: true

  defp certificate_state(%{tls: tls} = assigns) when tls in [:loading, :idle] do
    ~H"""
    <.state tone="subtle">Checking…</.state>
    """
  end

  defp certificate_state(%{tls: {:error, _}} = assigns) do
    ~H"""
    <.state tone="error">No TLS handshake</.state>
    """
  end

  defp certificate_state(%{tls: {:ok, cert}} = assigns) do
    assigns = assign(assigns, :cert, cert)

    ~H"""
    <.state tone={cert_tone(@cert.status)}>{cert_words(@cert)}</.state>
    """
  end

  defp cert_tone(:valid), do: "success"
  defp cert_tone(:expiring), do: "warning"
  defp cert_tone(status) when status in [:expired, :self_signed, :name_mismatch], do: "error"

  defp cert_words(%{status: :valid} = cert),
    do: "Valid until #{format_day(cert.not_after)} (#{cert.days_remaining}d)"

  defp cert_words(%{status: :expiring} = cert),
    do: "Expires #{format_day(cert.not_after)} (#{cert.days_remaining}d)"

  defp cert_words(%{status: :expired} = cert), do: "Expired #{format_day(cert.not_after)}"
  defp cert_words(%{status: :self_signed}), do: "Self-signed"
  defp cert_words(%{status: :name_mismatch}), do: "Wrong name"

  # A certificate a browser rejects is the headline, with what it means and what to do; a
  # valid or merely expiring one is fully said by its row in the Network card.
  attr :tls, :any, required: true

  defp tls_notice(%{tls: {:error, reason}} = assigns) do
    assigns = assign(assigns, :reason, reason)

    ~H"""
    <.notice id="tls-problem" tone="error" title="Could not complete a TLS handshake">
      Nothing is answering on :443 for this name — the DNS record, the route, or the app
      itself is not up.
      <:details>{inspect(@reason)}</:details>
    </.notice>
    """
  end

  defp tls_notice(%{tls: {:ok, %{status: status} = cert}} = assigns)
       when status in [:self_signed, :name_mismatch, :expired] do
    assigns = assign(assigns, :cert, cert)

    ~H"""
    <.notice id="tls-problem" tone="error" title={tls_problem_title(@cert)}>
      {tls_problem_detail(@cert)}
      <:details>
        Issuer: {@cert.issuer}<span :if={@cert.sans != []}> · Covers: {Enum.join(@cert.sans, ", ")}</span>
      </:details>
    </.notice>
    """
  end

  defp tls_notice(assigns), do: ~H""

  defp tls_problem_title(%{status: :self_signed}), do: "The certificate is self-signed"
  defp tls_problem_title(%{status: :name_mismatch}), do: "The certificate is for another name"
  defp tls_problem_title(%{status: :expired}), do: "The certificate has expired"

  defp tls_problem_detail(%{status: :self_signed}),
    do: "Traefik is serving its default certificate — ACME never issued a real one."

  defp tls_problem_detail(%{status: :name_mismatch, subject: subject}),
    do: "The served certificate is for #{subject}, not this domain."

  defp tls_problem_detail(%{status: :expired}), do: "Browsers are rejecting this certificate."

  # The step a release STOPPED at — which is not the same as "a step that failed".
  #
  # An advisory step (`:verify_public_url`) records a failure and the saga carries on, so
  # a release can settle `:running` with a failed step on it. Reporting that as "Deploy
  # stopped at ..." would be flatly wrong: the deploy finished and the container is up;
  # only the URL check did not pass, which the release card already shows in place.
  defp failed_step(%Homelab.Deployments.Release{status: status}) when status == :running,
    do: nil

  defp failed_step(%Homelab.Deployments.Release{steps: steps}) when is_list(steps),
    do: Enum.find(Enum.sort_by(steps, & &1.position), &(&1.status == :failed))

  defp failed_step(_), do: nil

  # The newest release that touched this deployment failed and was rolled back, and the
  # deployment is still running. A rolled-back release leaves the row naming the container
  # that was there before it, so the row's status is what says that container is still
  # up. A later release that succeeds becomes the newest one and clears this. A rollback
  # that itself failed is left to `failed_step/1`: what is running then is not known to be
  # the previous version.
  defp last_deploy_failed?(%Homelab.Deployments.Release{status: :rolled_back}, deployment),
    do: deployment.status == :running and is_binary(deployment.external_id)

  defp last_deploy_failed?(_release, _deployment), do: false

  # Where the app answers: only a reverse-proxied deployment with a domain has a URL, and
  # Traefik serves it over HTTPS.
  defp action_label(assigns, action, idle),
    do: DeploymentLifecycle.label(assigns.lifecycle_pending, assigns.deployment.id, action, idle)

  defp public_url(deployment) do
    if Access.proxy_mode?(deployment) and is_binary(deployment.domain) and
         deployment.domain != "" do
      "https://#{deployment.domain}"
    end
  end

  defp access_label(deployment) do
    key = deployment |> Access.effective_exposure() |> Access.access_of()
    {_key, label, _help} = List.keyfind(Access.access_choices(), key, 0)
    label
  end

  defp auth_label(deployment) do
    key = deployment |> Access.effective_exposure() |> Access.auth_of()
    {_key, label, _help} = List.keyfind(Access.auth_choices(), key, 0)
    label
  end

  defp status_tone(:running), do: "success"
  defp status_tone(:pending), do: "warning"
  defp status_tone(:deploying), do: "info"
  defp status_tone(status) when status in [:failed, :removing], do: "error"
  defp status_tone(_status), do: "subtle"

  # With no `memory_mb` the container runs without a memory limit.
  defp memory_limit(deployment) do
    case Access.effective_resource_limits(deployment)["memory_mb"] do
      mb when is_number(mb) -> format_bytes(mb * 1_048_576)
      _ -> "No limit"
    end
  end

  # Docker reports a 0 memory limit for a container with none set, so a 0 limit is left
  # out rather than shown as "of 0 B".
  defp memory_in_use(stats) do
    usage = format_bytes(stats.memory_usage || 0)

    case stats.memory_limit do
      limit when is_number(limit) and limit > 0 -> "#{usage} of #{format_bytes(limit)}"
      _ -> usage
    end
  end

  defp format_moment(datetime), do: Calendar.strftime(datetime, "%b %-d, %H:%M")
  defp format_day(datetime), do: Calendar.strftime(datetime, "%b %-d, %Y")
end
