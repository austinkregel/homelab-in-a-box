defmodule HomelabWeb.DeploymentLive.OverviewTab do
  @moduledoc """
  The Overview tab of a deployment: its identity and lifecycle actions, the TLS
  certificate the domain is serving, why the last deploy stopped, the production
  readiness checklist, details and live resource usage.
  """
  use HomelabWeb, :html

  import HomelabWeb.DeploymentLive.Components

  alias Homelab.Deployments.Access

  attr :deployment, :map, required: true
  attr :driving_release, :any, required: true
  attr :step_subjects, :map, required: true
  attr :tls, :any, required: true
  attr :readiness, :list, required: true
  attr :resource_stats, :map, required: true

  def tab(assigns) do
    ~H"""
    <div id="overview-tab" class="space-y-4">
      <div class="flex flex-col sm:flex-row sm:items-center sm:justify-between gap-4">
        <div class="flex items-center gap-5">
          <div class="w-14 h-14 rounded-lg bg-primary/10 flex items-center justify-center overflow-hidden">
            <img
              :if={@deployment.app_template.logo_url}
              src={@deployment.app_template.logo_url}
              alt=""
              class="w-full h-full object-contain"
            />
            <.icon
              :if={!@deployment.app_template.logo_url}
              name="hero-cube"
              class="size-7 text-primary"
            />
          </div>
          <div>
            <h1 class="text-2xl font-bold text-base-content">{@deployment.app_template.name}</h1>
            <.status_pill status={@deployment.status} />
          </div>
        </div>
        <div id="deployment-actions" class="flex flex-wrap gap-2">
          <button
            :if={@deployment.status in [:stopped, :failed]}
            id="start-deployment"
            type="button"
            phx-click="start"
            class={[
              action_button(),
              "px-4 py-2 text-sm bg-success text-success-content hover:bg-success/90"
            ]}
          >
            Start
          </button>
          <button
            :if={@deployment.status == :running}
            id="stop-deployment"
            type="button"
            phx-click="stop"
            class={[
              action_button(),
              "px-4 py-2 text-sm bg-warning text-warning-content hover:bg-warning/90"
            ]}
          >
            Stop
          </button>
          <button
            :if={@deployment.status == :running && @deployment.external_id}
            id="restart-deployment"
            type="button"
            phx-click="restart"
            class={[
              action_button(),
              "px-4 py-2 text-sm bg-info text-info-content hover:bg-info/90"
            ]}
          >
            Restart
          </button>
          <.redeploy_button
            id="overview-redeploy"
            release={@driving_release}
            size="px-4 py-2 text-sm"
            subjects={@step_subjects}
          />
          <button
            id="delete-deployment"
            type="button"
            phx-click="delete"
            data-confirm="Are you sure you want to delete this deployment?"
            class={[action_button(), "px-4 py-2 text-sm bg-error/10 text-error hover:bg-error/20"]}
          >
            Delete
          </button>
        </div>
      </div>
      <.tls_card tls={@tls} domain={@deployment.domain} />
      <div
        :if={@deployment.status == :failed && @deployment.error_message}
        id="deployment-error"
        class="rounded-lg bg-error/10 border border-error/20 px-4 py-3 flex items-start gap-3"
      >
        <.icon name="hero-exclamation-triangle" class="size-5 text-error flex-shrink-0 mt-0.5" />
        <div>
          <p class="text-sm font-semibold text-error">Deployment failed</p>
          <p class="text-sm text-error/80 mt-0.5 font-mono">{@deployment.error_message}</p>
        </div>
      </div>

      <%!-- Why the stack is stuck: a companion's failure lives on the app's
            release, so surface the failed step here even when this row has no
            error of its own. --%>
      <div
        :if={failed_step(@driving_release)}
        id="release-failure"
        class="rounded-lg bg-error/10 border border-error/20 px-4 py-3 flex items-start gap-3"
      >
        <.icon name="hero-exclamation-triangle" class="size-5 text-error flex-shrink-0 mt-0.5" />
        <div class="min-w-0">
          <p class="text-sm font-semibold text-error">
            Deploy stopped at "{step_headline(
              failed_step(@driving_release),
              @driving_release,
              @step_subjects
            )}"
          </p>
          <p
            :if={failed_step(@driving_release).reason_message}
            class="text-sm text-error/80 mt-0.5 font-mono break-words"
          >
            {failed_step(@driving_release).reason_message}
          </p>
          <p class="text-xs text-error/60 mt-1">
            See the Releases tab for every step, or use "Re-run deploy" to try again.
          </p>
        </div>
      </div>

      <%!-- Production-readiness checklist: the bridge from iterating to prod --%>
      <div id="readiness-checklist" class="rounded-lg bg-base-100 p-4 border border-base-content/5">
        <div class="flex items-center justify-between mb-3">
          <h3 class="text-sm font-semibold text-base-content/70">Production readiness</h3>
          <span class="text-xs text-base-content/40">
            {Enum.count(@readiness, &(&1.status == :pass))} / {length(@readiness)} ready
          </span>
        </div>
        <ul class="space-y-2.5">
          <li
            :for={check <- Enum.sort_by(@readiness, &(&1.status == :pass))}
            id={"readiness-#{check.key}"}
            class="flex items-start gap-3"
          >
            <.icon
              name={
                if(check.status == :pass,
                  do: "hero-check-circle-mini",
                  else: "hero-exclamation-circle-mini"
                )
              }
              class={[
                "size-4 mt-0.5 flex-shrink-0",
                if(check.status == :pass, do: "text-success", else: "text-warning")
              ]}
            />
            <div class="flex-1 min-w-0">
              <p class="text-sm font-medium text-base-content">{check.title}</p>
              <p class="text-xs text-base-content/40">{check.detail}</p>
            </div>
            <button
              :if={check.status == :gap}
              id={"readiness-fix-#{check.key}"}
              type="button"
              phx-click="switch_tab"
              phx-value-tab={check.fix_tab}
              class="text-xs font-medium text-primary hover:text-primary/80 flex-shrink-0"
            >
              Fix →
            </button>
          </li>
        </ul>
      </div>

      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <div id="deployment-details" class="rounded-lg bg-base-100 p-4 border border-base-content/5">
          <h3 class="text-sm font-semibold text-base-content/70 mb-4">Details</h3>
          <dl class="space-y-3 text-sm">
            <div>
              <dt class="text-base-content/50 flex items-center justify-between gap-2">
                <span>Image</span>
                <%!-- The image used to be a dead end here: displayed, never editable,
                      with nothing to say where it could be changed. Matches the
                      readiness checklist's "Fix →" affordance. --%>
                <button
                  type="button"
                  phx-click="switch_tab"
                  phx-value-tab="settings"
                  class="text-xs font-medium text-primary hover:text-primary/80 cursor-pointer"
                >
                  Change →
                </button>
              </dt>
              <dd class="font-mono text-base-content">
                {Access.effective_image(@deployment)}
                <span
                  :if={Access.image_overridden?(@deployment)}
                  class="ml-1 px-1.5 py-0.5 rounded text-[10px] font-sans font-medium bg-primary/10 text-primary"
                >
                  Pinned
                </span>
              </dd>
            </div>
            <div>
              <dt class="text-base-content/50">Domain</dt>
              <dd class="text-base-content">{@deployment.domain || "—"}</dd>
            </div>
            <div>
              <dt class="text-base-content/50">Space</dt>
              <dd class="text-base-content">{@deployment.tenant.name}</dd>
            </div>
            <div>
              <dt class="text-base-content/50">Created</dt>
              <dd class="text-base-content">{format_datetime(@deployment.inserted_at)}</dd>
            </div>
            <div>
              <dt class="text-base-content/50">External ID</dt>
              <dd class="font-mono text-base-content/70 text-xs">
                {@deployment.external_id || "—"}
              </dd>
            </div>
          </dl>
        </div>

        <div
          :if={@resource_stats}
          id="resource-usage"
          class="rounded-lg bg-base-100 p-4 border border-base-content/5"
        >
          <h3 class="text-sm font-semibold text-base-content/70 mb-4">Resource usage</h3>
          <div class="space-y-4">
            <div>
              <div class="flex justify-between text-xs mb-1">
                <span class="text-base-content/50">CPU</span>
                <span class="text-base-content">
                  {Float.round(@resource_stats.cpu_percent || 0, 1)}%
                </span>
              </div>
              <div class="h-2 rounded-full bg-base-200 overflow-hidden">
                <div
                  class="h-full bg-primary rounded-full transition-all"
                  style={"width: #{min_val(@resource_stats.cpu_percent || 0, 100)}%"}
                >
                </div>
              </div>
            </div>
            <div>
              <div class="flex justify-between text-xs mb-1">
                <span class="text-base-content/50">Memory</span>
                <span class="text-base-content">
                  {format_bytes(@resource_stats.memory_usage || 0)} / {format_bytes(
                    @resource_stats.memory_limit || 0
                  )}
                </span>
              </div>
              <div class="h-2 rounded-full bg-base-200 overflow-hidden">
                <div
                  class="h-full bg-info rounded-full transition-all"
                  style={"width: #{memory_percent(@resource_stats)}%"}
                >
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp memory_percent(stats) do
    usage = stats.memory_usage || 0
    limit = stats.memory_limit

    # Docker reports a 0 memory_limit for containers with no limit set; `|| 1`
    # doesn't catch 0 (truthy in Elixir), so guard explicitly to avoid a
    # divide-by-zero ArithmeticError.
    if is_number(limit) and limit > 0 do
      min_val(round(usage / limit * 100), 100)
    else
      0
    end
  end

  defp min_val(a, b) when a < b, do: a
  defp min_val(_, b), do: b

  # The first step that failed on a release, if any — the reason the stack stalled.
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

  # What the domain is ACTUALLY serving, read from the live TLS handshake rather than
  # from Traefik's opinion — Traefik reports a router as "active" even while it serves
  # its self-signed default because ACME failed, which is the exact failure mode a
  # custom (non-wildcard) domain hits.
  attr :tls, :any, required: true
  attr :domain, :string, default: nil

  defp tls_card(assigns) do
    ~H"""
    <div
      :if={@tls != :no_domain}
      id="tls-card"
      class="rounded-lg bg-base-100 border border-base-content/5 p-4"
    >
      <div class="flex items-center justify-between gap-3">
        <div class="flex items-center gap-2">
          <.icon name="hero-lock-closed" class="size-4 text-base-content/40" />
          <span class="text-sm font-semibold text-base-content">TLS certificate</span>
          <span class="text-[11px] text-base-content/40">{@domain}</span>
        </div>
        <button
          type="button"
          phx-click="recheck_tls"
          class="text-[11px] text-primary hover:text-primary/80 cursor-pointer"
        >
          Re-check
        </button>
      </div>

      <p :if={@tls in [:loading, :idle]} class="mt-2 text-xs text-base-content/40">
        Checking the certificate being served…
      </p>

      <div :if={match?({:error, _}, @tls)} class="mt-2 flex items-start gap-2">
        <.icon name="hero-exclamation-triangle" class="size-4 text-error shrink-0 mt-0.5" />
        <div>
          <p class="text-xs font-medium text-error">Could not complete a TLS handshake</p>
          <p class="text-[11px] text-base-content/40">
            Nothing is answering on :443 for this name — the DNS record, the route, or the
            app itself is not up. {inspect(elem(@tls, 1))}
          </p>
        </div>
      </div>

      <div :if={match?({:ok, _}, @tls)} class="mt-3 space-y-2">
        <% cert = elem(@tls, 1) %>
        <div class="flex items-center gap-2">
          <span class={[
            "px-2 py-0.5 rounded text-[10px] font-semibold uppercase tracking-wide",
            tls_badge_class(cert.status)
          ]}>
            {tls_status_label(cert.status)}
          </span>
          <span class="text-xs text-base-content/60">
            {tls_status_detail(cert)}
          </span>
        </div>

        <dl class="grid grid-cols-2 gap-x-6 gap-y-1 text-[11px]">
          <div class="flex justify-between">
            <dt class="text-base-content/40">Issuer</dt>
            <dd class="text-base-content/70 font-medium truncate ml-2">{cert.issuer}</dd>
          </div>
          <div class="flex justify-between">
            <dt class="text-base-content/40">Expires</dt>
            <dd class={[
              "font-medium ml-2",
              if(cert.days_remaining <= 21, do: "text-warning", else: "text-base-content/70")
            ]}>
              {Calendar.strftime(cert.not_after, "%Y-%m-%d")} ({cert.days_remaining}d)
            </dd>
          </div>
          <div class="flex justify-between col-span-2">
            <dt class="text-base-content/40">Covers</dt>
            <dd class="text-base-content/70 font-medium ml-2 truncate">
              {Enum.join(cert.sans, ", ")}
            </dd>
          </div>
        </dl>
      </div>
    </div>
    """
  end

  # A self-signed cert is the headline: the browser rejects it outright, and it is what
  # Traefik serves when ACME could not issue for this name.
  defp tls_status_label(:valid), do: "Valid"
  defp tls_status_label(:expiring), do: "Expiring"
  defp tls_status_label(:expired), do: "Expired"
  defp tls_status_label(:self_signed), do: "Self-signed"
  defp tls_status_label(:name_mismatch), do: "Wrong name"

  defp tls_badge_class(:valid), do: "bg-success/10 text-success"
  defp tls_badge_class(:expiring), do: "bg-warning/10 text-warning"

  defp tls_badge_class(status) when status in [:expired, :self_signed, :name_mismatch],
    do: "bg-error/10 text-error"

  defp tls_status_detail(%{status: :self_signed}),
    do: "Traefik is serving its default certificate — ACME never issued a real one."

  defp tls_status_detail(%{status: :name_mismatch, subject: subject}),
    do: "The served certificate is for #{subject}, not this domain."

  defp tls_status_detail(%{status: :expired}), do: "Browsers are rejecting this certificate."

  defp tls_status_detail(%{status: :expiring, days_remaining: days}),
    do: "Renews automatically; #{days} days left."

  defp tls_status_detail(%{issuer: issuer}), do: "Issued by #{issuer}."
end
