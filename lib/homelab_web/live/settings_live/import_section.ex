defmodule HomelabWeb.SettingsLive.ImportSection do
  @moduledoc """
  The Import section of Settings: deployments stranded on Swarm, imports that never
  finished, the adoption and managed roots it imports with (set under Infrastructure), and
  the discover → preview → apply flow that adopts an existing stack.
  """
  use HomelabWeb, :html

  alias Homelab.Deployments
  alias Homelab.Deployments.Releases

  attr :stranded, :list, required: true

  attr :stranded_error, :string,
    required: true,
    doc: "why the daemon could not be asked; nil when it answered"

  attr :incomplete_imports, :list, required: true
  attr :adoption_root, :string, required: true
  attr :managed_root, :string, required: true
  attr :adoption_total, :integer, required: true
  attr :import_services, :list, required: true, doc: "nil until discovery has run"
  attr :import_existing, :map, required: true
  attr :import_selected, :any, required: true, doc: "a `MapSet` of service names"
  attr :import_strategy, :atom, required: true
  attr :import_plan, :map, required: true
  attr :import_error, :string, required: true
  attr :import_result, :list, required: true
  attr :import_tenant_id, :integer, required: true
  attr :tenants, :list, required: true

  def section(assigns) do
    ~H"""
    <div class="hl-settings">
      <%!-- Deployments whose workload still belongs to Swarm after the orchestrator was
            switched. Shown here rather than on each deployment page because the operator
            arrives looking for "why does the UI say my running container is missing", and
            this is the answer to all of them at once. --%>
      <.settings_group
        :if={@stranded_error}
        id="import-stranded-error"
        title="Deployments still running under Docker Swarm"
      >
        <div class="px-6 py-4">
          <.notice
            id="import-stranded-error-notice"
            tone="error"
            title="Docker could not say which deployments still run under Swarm"
          >
            Asking for its Swarm services and their task containers failed: <span class="hl-mono">{@stranded_error}</span>. Until it answers, a deployment still running as a Swarm service cannot be listed here or reclaimed.
          </.notice>
        </div>
      </.settings_group>

      <.settings_group
        :if={@stranded != []}
        id="import-stranded"
        title={"#{length(@stranded)} deployment(s) still running under Docker Swarm"}
      >
        <div class="px-6 py-4">
          <.notice
            id="import-stranded-notice"
            tone="warning"
            title="Their containers run, but read as Container not found"
          >
            They were deployed as Swarm services, so the platform looks each one up by what is
            actually a service id. Reclaiming removes the Swarm service and recreates the
            workload under the active orchestrator. The volumes are untouched, so the data
            carries over; the service is briefly down while it is recreated.
          </.notice>
        </div>
        <.import_row
          :for={entry <- @stranded}
          id={"import-stranded-#{entry.deployment.id}"}
          label={entry.deployment.app_template.name}
        >
          <:help>
            <span :if={entry.service_name} class="hl-mono">{entry.service_name}</span>
            <span :if={is_nil(entry.service_name)}>Swarm service removed</span>
            · service <span class="hl-mono">{String.slice(entry.service_id, 0, 12)}</span>
            · {length(entry.containers)} task container(s)
          </:help>
          <button
            type="button"
            id={"import-reclaim-#{entry.deployment.id}"}
            phx-click="reclaim_deployment"
            phx-value-id={entry.deployment.id}
            data-confirm={"Remove the Swarm service for #{entry.deployment.app_template.name} and recreate it under the active orchestrator? It will be briefly unavailable."}
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            Reclaim
          </button>
        </.import_row>
      </.settings_group>

      <%!-- Read-only, on purpose. These rows are the residue of imports that never
            finished — including the ones the inert space selector left in the wrong space.
            The policy in docs/operations.md is that a fix stops the damage and never
            rewrites existing rows, because the platform cannot tell damage from a deliberate
            choice. So this lists them and offers no button that changes them. --%>
      <.settings_group
        :if={@incomplete_imports != []}
        id="import-incomplete"
        title={"#{length(@incomplete_imports)} import(s) that never finished"}
        description="Adopted deployments still pending with no container of their own: a previous import planned them and did not complete."
      >
        <div class="px-6 py-4">
          <.notice id="import-incomplete-notice" tone="info" title="Nothing is changed automatically">
            A half-finished import and a deliberate choice look identical from here. Open one to
            retry or remove it.
          </.notice>
        </div>
        <.import_row
          :for={deployment <- @incomplete_imports}
          id={"import-incomplete-#{deployment.id}"}
          label={deployment.app_template.name}
        >
          <:help>
            In {deployment.tenant.name} · deployment {deployment.id} ·
            <span class="hl-mono">{deployment.app_template.slug}</span>
            · pending, no container
          </:help>
          <.link
            id={"import-incomplete-open-#{deployment.id}"}
            navigate={~p"/deployments/#{deployment.id}"}
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            Open
          </.link>
        </.import_row>
      </.settings_group>

      <.settings_group id="import-stack" title="Import existing stack">
        <.setting_row
          id="import-scan-row"
          label="Scan for containers"
          help="Looks for containers with a folder mount under the adoption root."
        >
          <button
            type="button"
            id="import-discover"
            phx-click="run_discovery"
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            {if(@import_services, do: "Re-scan", else: "Discover")}
          </button>
          <:note :if={is_nil(@import_services) && is_nil(@import_error)}>Not scanned yet</:note>
        </.setting_row>

        <div :if={@import_error} class="px-6 pb-4">
          <.notice id="import-error" tone="error" title="Discovery did not run">
            {@import_error}
          </.notice>
        </div>

        <%!-- Read-only here: both roots are set under Infrastructure. The managed root is
              shown beside the adoption root because an unset one blocks every import that
              copies data. --%>
        <div id="import-roots">
          <.setting_row
            id="import-adoption-root-row"
            label="Adoption root"
            help="A container is adoptable when one of its folder mounts lives under this host path."
          >
            <span id="import-adoption-root" class="hl-mono">{@adoption_root || "Not set"}</span>
          </.setting_row>

          <.setting_row
            id="import-managed-root-row"
            label="Managed root"
            help="The host path imported data is copied into."
          >
            <span :if={@managed_root} id="import-managed-root" class="hl-mono">
              {@managed_root}
            </span>
            <.state :if={is_nil(@managed_root)} id="import-managed-root-unset" tone="error">
              Not set
            </.state>
          </.setting_row>

          <div :if={is_nil(@managed_root)} class="px-6 pb-4">
            <.notice
              id="import-managed-root-notice"
              tone="error"
              title="Managed root not set: imports that copy data are blocked."
            >
              This instance runs in a container, so there is no safe default:
              <code>~/homelab-managed</code>
              means <code>/root/homelab-managed</code>
              in here, and the daemon would apply that to the host. Set an absolute host path
              under Infrastructure (or the <code>HOMELAB_MANAGED_ROOT</code>
              env var).
            </.notice>
          </div>

          <.setting_row
            id="import-roots-edit-row"
            label="Storage roots"
            help="Both roots are set under Infrastructure."
          >
            <.link
              id="import-roots-edit"
              patch={~p"/settings?section=infrastructure"}
              class="hl-btn hl-btn-sm hl-btn-secondary"
            >
              Change in Infrastructure
            </.link>
          </.setting_row>
        </div>
      </.settings_group>

      <.settings_group
        :if={is_list(@import_services) && is_nil(@import_error)}
        id="import-discovered"
        title="Discovered"
        description={"#{length(@import_services)} found · #{MapSet.size(@import_selected)} selected"}
      >
        <div :if={@import_services == []} class="px-6 py-4">
          <.notice id="import-nothing-found" tone="warning" title="Nothing adoptable found">
            Scanned <strong>{@adoption_total || 0}</strong>
            container(s); none had a folder mount under <code>{@adoption_root}</code>. Either the
            root is wrong, or the old stack's containers no longer exist: adoption reads
            containers from Docker, not <code>docker-compose.yml</code>
            files, so a stack that has been <code>compose down</code>ed has nothing left to
            discover. Bring it back up first; your folders are untouched.
          </.notice>
        </div>

        <.import_row
          :for={svc <- @import_services}
          id={"import-service-row-#{svc.name}"}
          label={svc.name}
        >
          <:help>
            <span class="hl-mono">{svc.image}</span>{if svc.user, do: " · uid #{svc.user}"}
            <div :for={m <- svc.preserve} class="hl-mono">{m.target} ← {m.source}</div>
            <%!-- Listed, not just counted. These are the mounts the import will NOT back up
                  or copy, and the operator is the only one who can tell whether that is
                  right — a NAS share should be passed through, a data dir that merely sits
                  outside the adoption root probably means the root is set wrong. --%>
            <div :for={m <- Map.get(svc, :external, [])} class="hl-mono">
              {m.target} ← {m.source} · mounted as-is, not copied
            </div>
            <%!-- A failed import leaves the original container untouched and unlabelled,
                  so discovery offers it again as though nothing had happened — while a
                  :pending deployment and an adopted template already exist from the
                  previous attempt. Say so, with retry framing, instead of presenting it
                  as a new candidate. --%>
            <.existing_adoption
              :if={existing = Map.get(@import_existing, svc.name)}
              service={svc.name}
              existing={existing}
            />
          </:help>
          <.switch
            id={"import-service-#{svc.name}"}
            checked={MapSet.member?(@import_selected, svc.name)}
            label={"Import #{svc.name}"}
            phx-click="toggle_import_service"
            phx-value-name={svc.name}
          />
          <:note :if={mount_counts(svc) != []}>{Enum.join(mount_counts(svc), " · ")}</:note>
        </.import_row>
      </.settings_group>

      <.settings_group
        :if={@import_services not in [nil, []] && is_nil(@import_error)}
        id="import-data-location"
        title="Data location"
      >
        <.setting_row
          id="import-strategy-row"
          label="Data location"
          help="Copy into a managed home copies each folder, then cuts over to the copy; originals are never written to, and it needs free disk for a second copy. Keep the folders where they are copies nothing and needs no extra disk, but leaves no second copy: a verified backup is the only recovery."
        >
          <div
            id="import-strategy"
            class="flex flex-col items-end gap-2"
            role="group"
            aria-label="Data location"
          >
            <button
              :for={
                {value, label} <- [
                  {:migrate, "Copy into a managed home"},
                  {:in_place, "Keep the folders where they are"}
                ]
              }
              type="button"
              id={"import-strategy-#{value}"}
              phx-click="select_import_strategy"
              phx-value-strategy={value}
              aria-pressed={to_string(@import_strategy == value)}
              class={["hl-btn hl-btn-sm hl-btn-secondary", @import_strategy == value && "hl-primary"]}
            >
              {label}
            </button>
          </div>
        </.setting_row>
      </.settings_group>

      <.settings_group
        :if={@import_services not in [nil, []] && is_nil(@import_error)}
        id="import-migration-plan"
        title="Migration plan"
        description={@import_plan && "#{count(length(@import_plan.services), "service")} · not run"}
      >
        <.setting_row
          id="import-preview-row"
          label="Plan"
          help="Lists every step without running it."
        >
          <button
            type="button"
            id="import-preview"
            phx-click="preview_plan"
            disabled={MapSet.size(@import_selected) == 0}
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            Preview migration plan
          </button>
          <:note :if={MapSet.size(@import_selected) == 0}>Select a service first</:note>
        </.setting_row>

        <%= if @import_plan do %>
          <.table_well
            id="import-plan-steps"
            rows={plan_rows(@import_plan)}
            row_id={&"import-plan-step-#{&1.index}"}
          >
            <:col :let={row} label="Phase">{phase_label(row.phase)}</:col>
            <:col :let={row} label="Step" mono>{row.step.type}</:col>
            <:col :let={row} label="Target">
              <%= case plan_step_target(row.step) do %>
                <% {:container, id} -> %>
                  <span class="hl-mono">{String.slice(id, 0, 12)}</span>
                <% {:text, text} -> %>
                  {text}
              <% end %>
            </:col>
          </.table_well>

          <%!-- The form is load-bearing, not decoration. LiveView serializes a change
                event from the input's OWNING FORM (`serializeForm(inputEl.form, ...)`);
                a bare input with `phx-change` and no ancestor form throws
                "form events require the input to be inside a form" in the browser and
                the event never reaches the server. This select had none, so choosing a
                space did nothing at all and every import silently landed in whichever
                space happened to be first. --%>
          <.form for={%{}} as={:import} id="import-tenant-form" phx-change="select_import_tenant">
            <.setting_row id="import-tenant-row" label="Import into space">
              <select
                name="tenant_id"
                id="import-tenant-select"
                aria-label="Import into space"
                class="hl-input"
              >
                <option
                  :for={tenant <- @tenants}
                  value={tenant.id}
                  selected={tenant.id == @import_tenant_id}
                >
                  {tenant.name}
                </option>
              </select>
            </.setting_row>
          </.form>

          <.setting_row
            id="import-apply-row"
            label="Apply"
            help="Briefly stops each selected service and cuts it over to a managed container. Originals are kept and never deleted."
          >
            <button
              type="button"
              id="import-apply"
              phx-click="apply_import"
              disabled={is_nil(@import_tenant_id)}
              data-confirm="This briefly stops each selected service and cuts it over to a managed container. Originals are kept and never deleted. Continue?"
              class="hl-btn hl-btn-sm hl-btn-primary"
            >
              Apply — run migration
            </button>
          </.setting_row>
        <% end %>
      </.settings_group>

      <.settings_group
        :if={@import_result}
        id="import-result"
        title="Import started"
        description="Follow each one's progress on its Releases tab."
      >
        <.setting_row
          :for={r <- @import_result}
          id={"import-result-#{r.deployment_id}"}
          label={r.service}
        >
          <.link
            id={"import-result-open-#{r.deployment_id}"}
            navigate={~p"/deployments/#{r.deployment_id}"}
            class="hl-btn hl-btn-sm hl-btn-secondary"
          >
            Open
          </.link>
        </.setting_row>
      </.settings_group>
    </div>
    """
  end

  # A `setting_row` whose help holds markup: mono values, mount lines, a link.
  attr :id, :string, required: true
  attr :label, :string, required: true
  slot :help, required: true
  slot :inner_block, required: true, doc: "the control"
  slot :note, doc: "a fact under the control"

  defp import_row(assigns) do
    ~H"""
    <div id={@id} class="hl-setting">
      <div class="min-w-0">
        <div class="hl-setting-label">{@label}</div>
        <div class="hl-setting-help break-words">{render_slot(@help)}</div>
      </div>
      <div class="hl-setting-control">
        {render_slot(@inner_block)}
        <span :for={note <- @note} class="hl-setting-note">{render_slot(note)}</span>
      </div>
    </div>
    """
  end

  attr :service, :string, required: true
  attr :existing, :map, required: true

  defp existing_adoption(assigns) do
    ~H"""
    <div id={"import-existing-#{@service}"} class="mt-1">
      <strong class="text-ink">Already imported into {@existing.space || "another space"}</strong>,
      deployment <.link
        navigate={~p"/deployments/#{@existing.deployment_id}"}
        class="hl-mono text-primary-text hover:underline"
      >#{@existing.deployment_id}</.link>, status <span class="hl-mono">{@existing.status}</span>{if @existing.external_id,
        do: "",
        else: ", no container of its own yet"}. Importing again is a retry of that deployment,
      into {@existing.space || "the space it is in"} only.
    </div>
    <div :if={@existing.active_release} class="mt-2">
      Release <span class="hl-mono">#{@existing.active_release.id}</span>
      is still <span class="hl-mono">{@existing.active_release.status}</span>, so a retry is
      blocked.
      <div id={"import-abandon-lease-#{@existing.active_release.id}"} class="mt-1">
        <%= case lease_runner(@existing.active_release) do %>
          <% {:live, holder, expires} -> %>
            Runner <span class="hl-mono">{holder}</span>
            holds its lease until <span class="hl-mono">{format_lease_time(expires)}</span>
            and renews it while it works.
          <% {:lapsed, holder, expires} -> %>
            No runner holds its lease: <span class="hl-mono">{holder}</span>'s ran out at <span class="hl-mono">{format_lease_time(expires)}</span>.
          <% :none -> %>
            No runner holds its lease.
        <% end %>
      </div>
      <div id={"import-abandon-effect-#{@existing.active_release.id}"} class="mt-1">
        {abandon_effect(@existing.active_release)}
      </div>
      <div class="mt-2">
        <button
          type="button"
          id={"import-abandon-#{@existing.active_release.id}"}
          phx-click="abandon_release"
          phx-value-id={@existing.active_release.id}
          data-confirm={abandon_confirm(@service, @existing)}
          class="hl-btn hl-btn-sm hl-btn-danger"
        >
          Abandon release #{@existing.active_release.id}
        </button>
      </div>
    </div>
    """
  end

  defp abandon_effect(release) do
    live? = match?({:live, _holder, _expires}, lease_runner(release))

    cond do
      Deployments.route_move?(release) and live? ->
        "It moves the app onto a network of its own. Abandoning it puts the app's previous " <>
          "container back, once the step that runner is running has finished."

      Deployments.route_move?(release) ->
        "It moves the app onto a network of its own. Abandoning it puts the app's previous " <>
          "container back."

      live? ->
        "Abandoning marks it finished. The step or compensation that runner is running " <>
          "finishes first, then nothing else runs; a retry waits for it."

      true ->
        "Abandoning marks it finished. It stops nothing and deletes nothing."
    end
  end

  # The confirmation is part of the fix, not decoration: it names what will and will not be
  # touched, because the operation's whole value is that it is the exit which destroys
  # nothing, and an operator has no other way to know that.
  defp abandon_confirm(service, existing) do
    if Deployments.route_move?(existing.active_release),
      do:
        "Abandon release ##{existing.active_release.id} for #{service}?\n\n" <>
          abandon_effect(existing.active_release),
      else: abandon_confirm_untouched(service, existing)
  end

  defp abandon_confirm_untouched(service, existing) do
    "Abandon release ##{existing.active_release.id} for #{service}?\n\n" <>
      "WILL happen: the release is marked finished (failed) and stops blocking a retry " <>
      "of deployment ##{existing.deployment_id}.\n\n" <>
      "Will NOT happen: no container is stopped, started or removed; no volume, " <>
      "directory or file is deleted; no secret is revoked. Nothing this release already " <>
      "did is undone — a half-created container or a copied folder stays exactly where it " <>
      "is, and you should check the service by hand before retrying." <>
      runner_confirm(lease_runner(existing.active_release))
  end

  defp runner_confirm({:live, holder, expires}) do
    "\n\nStill running: #{holder} holds its lease until #{format_lease_time(expires)}. " <>
      "The step or compensation it is running finishes first, then nothing else runs; " <>
      "a retry waits for it."
  end

  defp runner_confirm(_no_live_runner), do: ""

  # Who holds the release's lease, read from the release itself. A lease that has run out
  # belongs to a runner that is gone; one with no expiry was never taken.
  defp lease_runner(%{lease_owner: holder, lease_expires_at: %DateTime{} = expires} = release)
       when is_binary(holder) do
    if Releases.lease_active?(release, DateTime.utc_now()),
      do: {:live, holder, expires},
      else: {:lapsed, holder, expires}
  end

  defp lease_runner(_release), do: :none

  defp format_lease_time(datetime), do: Calendar.strftime(datetime, "%b %-d, %H:%M:%S UTC")

  # "1 preserve · 1 rebuildable · 1 mounted as-is", leaving out the kinds it has none of.
  defp mount_counts(svc) do
    [
      {length(svc.preserve), "preserve"},
      {length(svc.rebuildable), "rebuildable"},
      {length(Map.get(svc, :external, [])), "mounted as-is"},
      {length(svc.out_of_scope), "out of scope"}
    ]
    |> Enum.reject(fn {n, _} -> n == 0 end)
    |> Enum.map(fn {n, kind} -> "#{n} #{kind}" end)
  end

  # Every step of both phases, in run order, each tagged with its phase.
  defp plan_rows(plan) do
    (Enum.map(plan.phase1, &{1, &1}) ++ Enum.map(plan.phase2, &{2, &1}))
    |> Enum.with_index(fn {phase, step}, index -> %{index: index, phase: phase, step: step} end)
  end

  defp phase_label(1), do: "1 · Copy, stack stays up"
  defp phase_label(2), do: "2 · Cutover, one outage"

  # What a plan step acts on, from its resource_handle: the original container's id, how
  # many mount targets, or the service.
  defp plan_step_target(%{resource_handle: %{"container" => c}}), do: {:container, c}

  defp plan_step_target(%{resource_handle: %{"targets" => t}}) when is_list(t),
    do: {:text, count(length(t), "target")}

  defp plan_step_target(%{resource_handle: %{"service" => s}}), do: {:text, s}
  defp plan_step_target(_), do: {:text, "—"}

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"
end
