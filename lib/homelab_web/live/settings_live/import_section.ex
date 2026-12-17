defmodule HomelabWeb.SettingsLive.ImportSection do
  @moduledoc """
  The Import section of Settings: deployments stranded on Swarm, imports that never
  finished, the adoption and managed roots, and the discover → preview → apply flow that
  adopts an existing stack.
  """
  use HomelabWeb, :html

  attr :stranded, :list, required: true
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
    <div class="p-4 space-y-4">
      <%!-- Deployments whose workload still belongs to Swarm after the orchestrator was
            switched. Shown here rather than on each deployment page because the operator
            arrives looking for "why does the UI say my running container is missing", and
            this is the answer to all of them at once. --%>
      <div
        :if={@stranded != []}
        class="rounded-lg border border-warning/30 bg-warning/5 p-4 space-y-3"
      >
        <div>
          <h2 class="text-sm font-semibold text-base-content flex items-center gap-2">
            <.icon name="hero-exclamation-triangle" class="size-4 text-warning" />
            {length(@stranded)} deployment(s) still running under Docker Swarm
          </h2>
          <p class="text-xs text-base-content/60 mt-1 leading-relaxed">
            These were deployed as Swarm services, so their containers are running but the
            platform cannot see them — it looks up a container by what is actually a service
            id, which is why they read as <span class="font-mono">Container not found</span>.
            Reclaiming removes the Swarm service and recreates the workload under the active
            orchestrator. The volumes are untouched, so the data carries over; the service is
            briefly down while it is recreated.
          </p>
        </div>

        <div
          :for={entry <- @stranded}
          class="flex items-center justify-between gap-3 rounded-md bg-base-100 p-2.5"
        >
          <div class="min-w-0">
            <p class="text-sm text-base-content truncate">
              {entry.deployment.app_template.name}
              <span class="text-base-content/40 font-mono text-xs">
                {entry.service_name}
              </span>
            </p>
            <p class="text-[11px] text-base-content/40 font-mono">
              service {String.slice(entry.service_id, 0, 12)} · {length(entry.containers)} task container(s)
            </p>
          </div>
          <button
            type="button"
            phx-click="reclaim_deployment"
            phx-value-id={entry.deployment.id}
            data-confirm={"Remove the Swarm service for #{entry.deployment.app_template.name} and recreate it under the active orchestrator? It will be briefly unavailable."}
            class="px-3 py-1.5 rounded-md bg-warning text-warning-content text-xs font-medium hover:bg-warning/90 transition-colors cursor-pointer whitespace-nowrap"
          >
            Reclaim
          </button>
        </div>
      </div>

      <%!-- Read-only, on purpose. These rows are the residue of imports that never
            finished — including the ones the inert space selector left in the wrong space.
            PRODUCTION.md's policy is that a fix stops the bleeding and never rewrites
            existing rows, because the platform cannot tell damage from a deliberate
            choice. So this lists them and offers no button that changes them. --%>
      <div
        :if={@incomplete_imports != []}
        class="rounded-lg border border-base-content/[0.08] bg-base-200/40 p-4 space-y-3"
      >
        <div>
          <h2 class="text-sm font-semibold text-base-content flex items-center gap-2">
            <.icon name="hero-clock" class="size-4 text-base-content/40" />
            {length(@incomplete_imports)} import(s) that never finished
          </h2>
          <p class="text-xs text-base-content/60 mt-1 leading-relaxed">
            Adopted deployments still <span class="font-mono">pending</span>
            with no container of their own — a previous import planned them and did not
            complete. They are shown here and <strong>nothing is changed automatically</strong>:
            a half-finished import and a deliberate choice look identical from here. Open one
            to retry or remove it.
          </p>
        </div>

        <div
          :for={deployment <- @incomplete_imports}
          class="flex items-center justify-between gap-3 rounded-md bg-base-100 p-2.5"
        >
          <div class="min-w-0">
            <p class="text-sm text-base-content truncate">
              {deployment.app_template.name}
              <span class="text-base-content/40 text-xs">
                in {deployment.tenant.name}
              </span>
            </p>
            <p class="text-[11px] text-base-content/40 font-mono">
              deployment {deployment.id} · {deployment.app_template.slug} · pending, no container
            </p>
          </div>
          <.link
            navigate={~p"/deployments/#{deployment.id}"}
            class="px-3 py-1.5 rounded-md bg-base-content/10 text-xs font-medium hover:bg-base-content/15 transition-colors whitespace-nowrap"
          >
            Open
          </.link>
        </div>
      </div>

      <div class="flex items-start justify-between gap-4">
        <div>
          <h2 class="text-lg font-semibold text-base-content">Import existing stack</h2>
          <p class="text-sm text-base-content/50">
            Discover containers whose folders live under the adoption root below, and migrate
            them into managed, plane-owned volumes. Preview the plan, then Apply — your
            original containers are kept and never deleted.
          </p>
        </div>
        <button
          type="button"
          phx-click="run_discovery"
          class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-medium hover:bg-primary/90 transition-colors cursor-pointer whitespace-nowrap"
        >
          {if(@import_services, do: "Re-scan", else: "Discover")}
        </button>
      </div>

      <.form
        for={%{}}
        as={:adoption}
        id="adoption-root-form"
        phx-submit="save_adoption_root"
        class="rounded-lg bg-base-200/50 p-3 space-y-2"
      >
        <label class="block text-xs font-medium text-base-content/70">Adoption root</label>
        <div class="flex items-center gap-2">
          <input
            type="text"
            name="adoption[root]"
            value={@adoption_root}
            placeholder="/home/you/.homelab"
            class="flex-1 rounded-lg bg-base-100 border-0 text-sm font-mono text-base-content py-2 px-3"
          />
          <.button
            type="submit"
            label="Save"
            class="px-3 py-2 rounded-lg bg-base-content/10 text-sm font-medium whitespace-nowrap"
          />
        </div>
        <p class="text-[10px] text-base-content/40 leading-snug">
          A container is adoptable when one of its <strong>folder mounts</strong>
          lives under this path. This is a <strong>host</strong>
          path — it is matched against the source Docker reports, not against anything inside this container. The default
          (<code>~/homelab</code>) resolves to <code>/root/homelab</code>
          in here, which no host mount will ever match, so it almost always needs setting.
        </p>
      </.form>

      <%!-- The managed root belongs here, not only under Infrastructure: it is the OTHER
            half of the same decision, set in the same sitting, and an unset one is the
            more dangerous of the two. `PermanentHome` refuses to guess it on a
            containerized install rather than write adopted data to the host's
            /root/homelab-managed — a directory the operator never chose, that no backup
            covers, and that they will not think to look in. --%>
      <.form
        for={%{}}
        as={:managed}
        id="managed-root-form"
        phx-submit="save_managed_root"
        class={[
          "rounded-lg p-3 space-y-2",
          if(@managed_root, do: "bg-base-200/50", else: "bg-error/10 border border-error/25")
        ]}
      >
        <label class="block text-xs font-medium text-base-content/70">Managed root</label>
        <div class="flex items-center gap-2">
          <input
            type="text"
            name="managed[root]"
            value={@managed_root}
            placeholder="/home/you/homelab-managed"
            class="flex-1 rounded-lg bg-base-100 border-0 text-sm font-mono text-base-content py-2 px-3"
          />
          <.button
            type="submit"
            label="Save"
            class="px-3 py-2 rounded-lg bg-base-content/10 text-sm font-medium whitespace-nowrap"
          />
        </div>
        <p :if={@managed_root} class="text-[10px] text-base-content/40 leading-snug">
          The <strong>host</strong>
          disk where copied data physically lives, when you choose "Copy into a managed home".
          Needs headroom, and must be a local disk — a database on a network mount corrupts.
        </p>
        <p :if={is_nil(@managed_root)} class="text-[11px] text-error leading-snug">
          <strong>Not set — imports that copy data are blocked.</strong>
          This instance runs in a container, so there is no safe default:
          <code>~/homelab-managed</code>
          means <code>/root/homelab-managed</code>
          in here, and the daemon would apply that to the <strong>host</strong>. Set an
          absolute host path (or the <code>HOMELAB_MANAGED_ROOT</code>
          env var).
        </p>
      </.form>

      <div
        :if={@import_error}
        class="rounded-lg bg-error/10 border border-error/20 p-3 text-sm text-error"
      >
        {@import_error}
      </div>

      <div
        :if={@import_services == [] && is_nil(@import_error)}
        class="rounded-lg bg-warning/10 border border-warning/20 p-3 text-sm text-base-content/80"
      >
        <p class="font-medium mb-1">Nothing adoptable found.</p>
        <p class="text-xs leading-snug">
          Scanned <strong>{@adoption_total || 0}</strong>
          container(s); none had a folder mount under <code class="font-mono">{@adoption_root}</code>
          . Either the root above is wrong, or the old stack's containers no longer exist —
          adoption reads containers from Docker, not <code>docker-compose.yml</code>
          files, so a stack that has been <code>compose down</code>ed has nothing left to
          discover. Bring it back up first; your folders are untouched.
        </p>
      </div>

      <p
        :if={is_nil(@import_services) && is_nil(@import_error)}
        class="text-sm text-base-content/40 py-6 text-center"
      >
        Click <strong>Discover</strong> to scan the running daemon for in-scope services.
      </p>

      <p :if={@import_services == []} class="text-sm text-base-content/40 py-6 text-center">
        No in-scope services found under the adoption root.
      </p>

      <div :if={@import_services not in [nil, []]} class="space-y-2">
        <div
          :for={svc <- @import_services}
          class="rounded-lg border border-base-content/[0.06] p-3"
        >
          <label class="flex items-start gap-3 cursor-pointer">
            <input
              type="checkbox"
              checked={MapSet.member?(@import_selected, svc.name)}
              phx-click="toggle_import_service"
              phx-value-name={svc.name}
              class="mt-1 rounded"
            />
            <div class="min-w-0 flex-1">
              <div class="flex items-center gap-2 flex-wrap">
                <span class="font-semibold text-sm text-base-content">{svc.name}</span>
                <span class="text-[11px] text-base-content/40 font-mono">{svc.image}</span>
                <span
                  :if={svc.user}
                  class="text-[10px] bg-base-200 rounded px-1.5 py-0.5 text-base-content/60"
                >
                  uid {svc.user}
                </span>
              </div>

              <%!-- A failed import leaves the original container untouched and unlabelled,
                    so discovery offers it again as though nothing had happened — while a
                    :pending deployment and an adopted template already exist from the
                    previous attempt. Say so, with retry framing, instead of presenting it
                    as a new candidate. --%>
              <div
                :if={existing = Map.get(@import_existing, svc.name)}
                class="mt-2 rounded-md border border-warning/30 bg-warning/5 p-2 space-y-1.5"
              >
                <p class="text-[11px] text-base-content/80 leading-snug">
                  <strong>Already imported into {existing.space || "another space"}</strong>
                  — deployment
                  <.link
                    navigate={~p"/deployments/#{existing.deployment_id}"}
                    class="text-primary hover:underline font-mono"
                  >
                    #{existing.deployment_id}
                  </.link>
                  , status <span class="font-mono">{existing.status}</span>{if existing.external_id,
                    do: "",
                    else: ", no container of its own yet"}. Importing again is a
                  <strong>retry</strong>
                  of that same deployment, not a new one — and it can only be retried into
                  the space it is already in.
                </p>

                <div :if={existing.active_release} class="pt-1 border-t border-warning/20">
                  <p class="text-[11px] text-base-content/70 leading-snug">
                    Release <span class="font-mono">#{existing.active_release.id}</span>
                    is still <span class="font-mono">{existing.active_release.status}</span>, so a
                    retry is blocked. If it is stuck, abandon it — that only marks the release
                    finished; it stops nothing and deletes nothing.
                  </p>
                  <button
                    type="button"
                    phx-click="abandon_release"
                    phx-value-id={existing.active_release.id}
                    data-confirm={abandon_confirm(svc.name, existing)}
                    class="mt-1.5 px-2.5 py-1 rounded-md bg-warning/20 text-warning text-[11px] font-medium hover:bg-warning/30 transition-colors cursor-pointer"
                  >
                    Abandon release #{existing.active_release.id}
                  </button>
                </div>
              </div>
              <div class="flex items-center gap-1.5 mt-1.5 flex-wrap">
                <span
                  :if={svc.preserve != []}
                  class="text-[11px] font-semibold text-success bg-success/15 rounded px-2 py-0.5"
                >
                  {length(svc.preserve)} preserve
                </span>
                <span
                  :if={svc.rebuildable != []}
                  class="text-[11px] font-semibold text-info bg-info/15 rounded px-2 py-0.5"
                >
                  {length(svc.rebuildable)} rebuildable
                </span>
                <span
                  :if={Map.get(svc, :external, []) != []}
                  class="text-[11px] font-semibold text-warning bg-warning/15 rounded px-2 py-0.5"
                >
                  {length(Map.get(svc, :external, []))} mounted as-is
                </span>
                <span
                  :if={svc.out_of_scope != []}
                  class="text-[11px] font-semibold text-base-content/50 bg-base-content/10 rounded px-2 py-0.5"
                >
                  {length(svc.out_of_scope)} out of scope
                </span>
              </div>
              <ul :if={svc.preserve != []} class="mt-1.5 space-y-0.5">
                <li :for={m <- svc.preserve} class="text-[11px] text-base-content/45 font-mono">
                  {m.target} ← {m.source}
                </li>
              </ul>
              <%!-- Listed, not just counted. These are the mounts the import will NOT
              back up or copy, and the operator is the only one who can tell whether that
              is right — a NAS share should be passed through, a data dir that merely sits
              outside the adoption root probably means the root is set wrong. --%>
              <ul :if={Map.get(svc, :external, []) != []} class="mt-1.5 space-y-0.5">
                <li
                  :for={m <- Map.get(svc, :external, [])}
                  class="text-[11px] text-warning/70 font-mono"
                >
                  {m.target} ← {m.source} <span class="not-italic">· mounted as-is, not copied</span>
                </li>
              </ul>
            </div>
          </label>
        </div>

        <div class="mt-4 space-y-2">
          <p class="text-xs font-semibold text-base-content/70">Where should the data live?</p>

          <label class={[
            "flex gap-3 rounded-lg border p-3 cursor-pointer transition-colors",
            if(@import_strategy == :migrate,
              do: "border-primary bg-primary/5",
              else: "border-base-content/[0.06] hover:bg-base-content/[0.02]"
            )
          ]}>
            <input
              type="radio"
              name="import_strategy"
              value="migrate"
              checked={@import_strategy == :migrate}
              phx-click="select_import_strategy"
              phx-value-strategy="migrate"
              class="mt-0.5"
            />
            <div>
              <p class="text-sm font-medium text-base-content">Copy into a managed home</p>
              <p class="text-[11px] text-base-content/50 leading-snug">
                Copies each folder into storage this system owns, then cuts over onto the
                copy. Your original folders are never written to, so a failed import rolls
                back to bytes that were never touched. Needs enough free disk for a second
                copy, and takes as long as the copy takes.
              </p>
            </div>
          </label>

          <label class={[
            "flex gap-3 rounded-lg border p-3 cursor-pointer transition-colors",
            if(@import_strategy == :in_place,
              do: "border-primary bg-primary/5",
              else: "border-base-content/[0.06] hover:bg-base-content/[0.02]"
            )
          ]}>
            <input
              type="radio"
              name="import_strategy"
              value="in_place"
              checked={@import_strategy == :in_place}
              phx-click="select_import_strategy"
              phx-value-strategy="in_place"
              class="mt-0.5"
            />
            <div>
              <p class="text-sm font-medium text-base-content">
                Keep the folders where they are
              </p>
              <p class="text-[11px] text-base-content/50 leading-snug">
                Mounts your existing folders straight into the managed container. Nothing is
                copied, so it is near-instant and needs no extra disk — and the folders stay
                exactly where your compose files put them.
                <strong class="text-base-content/70">
                  There is no second copy to fall back on:
                </strong>
                the new container writes to the same directories, so a verified backup is
                the only thing standing between a bad import and your data.
              </p>
            </div>
          </label>
        </div>

        <button
          type="button"
          phx-click="preview_plan"
          disabled={MapSet.size(@import_selected) == 0}
          class="mt-3 px-4 py-2 rounded-lg bg-base-200 text-base-content text-sm font-medium hover:bg-base-300 transition-colors cursor-pointer disabled:opacity-50"
        >
          Preview migration plan
        </button>
      </div>

      <div :if={@import_plan} class="rounded-lg border border-base-content/[0.06] p-4 space-y-3">
        <h3 class="text-sm font-semibold text-base-content">
          Plan preview — {length(@import_plan.services)} service(s), not executed
        </h3>
        <div>
          <p class="text-xs font-semibold text-base-content/60 mb-1">
            Phase 1 — copy while the stack stays up
          </p>
          <ol class="list-decimal list-inside space-y-0.5">
            <li :for={step <- @import_plan.phase1} class="text-[11px] font-mono text-base-content/60">
              {step.type} {plan_step_detail(step)}
            </li>
          </ol>
        </div>
        <div>
          <p class="text-xs font-semibold text-warning/80 mb-1">
            Phase 2 — cutover (one outage; run only after Phase 1 is verified)
          </p>
          <ol class="list-decimal list-inside space-y-0.5">
            <li :for={step <- @import_plan.phase2} class="text-[11px] font-mono text-base-content/60">
              {step.type} {plan_step_detail(step)}
            </li>
          </ol>
        </div>

        <div class="flex items-end gap-3 pt-2 border-t border-base-content/[0.06]">
          <%!-- The form is load-bearing, not decoration. LiveView serializes a change
                event from the input's OWNING FORM (`serializeForm(inputEl.form, ...)`);
                a bare input with `phx-change` and no ancestor form throws
                "form events require the input to be inside a form" in the browser and
                the event never reaches the server. This select had none, so choosing a
                space did nothing at all and every import silently landed in whichever
                space happened to be first. --%>
          <.form for={%{}} as={:import} id="import-tenant-form" phx-change="select_import_tenant">
            <label class="text-xs text-base-content/60">
              Import into space
              <select
                name="tenant_id"
                id="import-tenant-select"
                class="mt-1 block rounded-lg border border-base-content/15 bg-base-100 px-3 py-1.5 text-sm"
              >
                <option
                  :for={tenant <- @tenants}
                  value={tenant.id}
                  selected={tenant.id == @import_tenant_id}
                >
                  {tenant.name}
                </option>
              </select>
            </label>
          </.form>
          <button
            type="button"
            phx-click="apply_import"
            disabled={is_nil(@import_tenant_id)}
            data-confirm="This briefly stops each selected service and cuts it over to a managed container. Originals are kept and never deleted. Continue?"
            class="px-4 py-2 rounded-lg bg-primary text-primary-content text-sm font-semibold hover:bg-primary/90 disabled:opacity-40 cursor-pointer"
          >
            Apply — run migration
          </button>
        </div>
      </div>

      <div :if={@import_result} class="rounded-lg border border-success/20 bg-success/5 p-4 space-y-1">
        <h3 class="text-sm font-semibold text-base-content mb-1">Import started</h3>
        <p :for={r <- @import_result} class="text-xs">
          <.link
            navigate={~p"/deployments/#{r.deployment_id}"}
            class="text-primary hover:underline font-mono"
          >
            {r.service}
          </.link>
          <span class="text-base-content/50">— follow progress on its Releases tab</span>
        </p>
      </div>
    </div>
    """
  end

  # The confirmation is part of the fix, not decoration: it names what will and will not be
  # touched, because the operation's whole value is that it is the exit which destroys
  # nothing, and an operator has no other way to know that.
  defp abandon_confirm(service, existing) do
    "Abandon release ##{existing.active_release.id} for #{service}?\n\n" <>
      "WILL happen: the release is marked finished (failed) and stops blocking a retry " <>
      "of deployment ##{existing.deployment_id}.\n\n" <>
      "Will NOT happen: no container is stopped, started or removed; no volume, " <>
      "directory or file is deleted; no secret is revoked. Nothing this release already " <>
      "did is undone — a half-created container or a copied folder stays exactly where it " <>
      "is, and you should check the service by hand before retrying."
  end

  # A short human summary of a plan step's resource_handle for the preview.
  defp plan_step_detail(%{resource_handle: %{"container" => c}}), do: "· #{c}"

  defp plan_step_detail(%{resource_handle: %{"targets" => t}}) when is_list(t),
    do: "· #{length(t)} target(s)"

  defp plan_step_detail(%{resource_handle: %{"service" => s}}), do: "· #{s}"
  defp plan_step_detail(_), do: ""
end
