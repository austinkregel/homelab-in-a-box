defmodule HomelabWeb.DeploymentLive.Components do
  @moduledoc """
  Components and formatters used by more than one tab of the deployment page: the
  status pill, the re-run button, the step labels a release is read through, and the
  byte and date formatting.
  """
  use HomelabWeb, :html

  alias Homelab.Deployments.Release

  attr :status, :atom, required: true

  def status_pill(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center gap-1.5 text-xs font-medium px-2.5 py-1 rounded-full",
      pill_classes(@status)
    ]}>
      <span class={["w-1.5 h-1.5 rounded-full", dot_color(@status)]}></span>
      {format_status(@status)}
    </span>
    """
  end

  defp pill_classes(:running), do: "bg-success/10 text-success"
  defp pill_classes(:pending), do: "bg-warning/10 text-warning"
  defp pill_classes(:deploying), do: "bg-info/10 text-info"
  defp pill_classes(:failed), do: "bg-error/10 text-error"
  defp pill_classes(:stopped), do: "bg-base-200 text-base-content/50"
  defp pill_classes(:removing), do: "bg-error/10 text-error"
  defp pill_classes(:completed), do: "bg-success/10 text-success"
  defp pill_classes(:planning), do: "bg-info/10 text-info"
  defp pill_classes(:provisioning), do: "bg-info/10 text-info"
  defp pill_classes(:rolling_back), do: "bg-warning/10 text-warning"
  defp pill_classes(:rolled_back), do: "bg-base-200 text-base-content/50"
  defp pill_classes(:rollback_failed), do: "bg-error/10 text-error"
  defp pill_classes(:compensating), do: "bg-warning/10 text-warning"
  defp pill_classes(:compensated), do: "bg-base-200 text-base-content/50"
  defp pill_classes(:skipped), do: "bg-base-200 text-base-content/50"
  defp pill_classes(:superseded), do: "bg-base-200 text-base-content/50"
  defp pill_classes(_), do: "bg-base-200 text-base-content/50"

  defp dot_color(:running), do: "bg-success"
  defp dot_color(:pending), do: "bg-warning"
  defp dot_color(:deploying), do: "bg-info"
  defp dot_color(:failed), do: "bg-error"
  defp dot_color(:completed), do: "bg-success"
  defp dot_color(_), do: "bg-base-content/30"

  def format_status(:running), do: "Running"
  def format_status(:pending), do: "Pending"
  def format_status(:deploying), do: "Deploying"
  def format_status(:failed), do: "Failed"
  def format_status(:stopped), do: "Stopped"
  def format_status(:removing), do: "Removing"
  def format_status(:completed), do: "Completed"
  def format_status(:planning), do: "Planning"
  def format_status(:provisioning), do: "Provisioning"
  def format_status(:rolling_back), do: "Rolling back"
  def format_status(:rolled_back), do: "Rolled back"
  def format_status(:rollback_failed), do: "Rollback failed"
  def format_status(:superseded), do: "Superseded"
  def format_status(:compensating), do: "Compensating"
  def format_status(:compensated), do: "Compensated"
  def format_status(:skipped), do: "Skipped"
  def format_status(status), do: to_string(status)

  def format_datetime(nil), do: "—"
  def format_datetime(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")

  def format_bytes(bytes) when is_number(bytes) and bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 1)} GB"

  def format_bytes(bytes) when is_number(bytes) and bytes >= 1_048_576,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  # Traffic in a short window is routinely kilobytes. Reporting that as "0.0 MB"
  # is indistinguishable from no traffic at all, which is the thing this page exists
  # to tell apart.
  def format_bytes(bytes) when is_number(bytes) and bytes >= 1024,
    do: "#{Float.round(bytes / 1024, 1)} KB"

  def format_bytes(bytes) when is_number(bytes), do: "#{round(bytes)} B"
  def format_bytes(_), do: "—"

  # The interaction half of every action button on this page: the cursor, the press, the
  # in-flight state. Held in one place because it is the half that was missing — the
  # buttons carried their colour and nothing else, so a click that enqueued an Oban job
  # and returned looked exactly like a click that did nothing, on a default arrow cursor.
  #
  # `phx-click-loading` is LiveView's own class, applied for as long as the event is
  # unacknowledged (the variant is declared in app.css). It covers the round trip; the
  # release card that appears afterwards covers the work.
  def action_button do
    "rounded-lg font-medium cursor-pointer transition-all active:scale-[0.97] " <>
      "phx-click-loading:opacity-60 phx-click-loading:cursor-wait phx-click-loading:scale-[0.97] " <>
      "disabled:cursor-not-allowed disabled:opacity-50 disabled:active:scale-100"
  end

  attr :id, :string, required: true
  attr :release, :any, required: true
  attr :size, :string, required: true
  attr :subjects, :map, default: %{}

  # Rendered in both states rather than hidden while a release runs. The button used to
  # carry `:if={can_redeploy?(...)}`, so pressing it made it disappear — which is a
  # signal, but not one that says a release started, and it reads identically to the
  # control having been removed. Disabled-and-labelled says which.
  def redeploy_button(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click="redeploy"
      disabled={not can_redeploy?(@release)}
      data-confirm="Re-run the deployment steps for this stack from the start?"
      class={[
        action_button(),
        @size,
        "shrink-0 inline-flex items-center gap-1.5 bg-primary text-primary-content hover:bg-primary/90"
      ]}
    >
      <%= if can_redeploy?(@release) do %>
        <.icon name="hero-arrow-path" class="size-4" /> Re-run deploy
      <% else %>
        <.icon name="hero-arrow-path" class="size-4 animate-spin" />
        {release_progress(@release, @subjects)}
      <% end %>
    </button>
    """
  end

  @doc """
  Whether "Re-run deploy" is offered for the release driving a deployment.

  Re-run is offered only when no release is in flight — a live saga must not be
  re-driven, and the one-active-per-deployment constraint would reject the plan.
  """
  def can_redeploy?(nil), do: true

  def can_redeploy?(%Release{} = r), do: Release.terminal?(r)

  def can_redeploy?(_), do: false

  @doc """
  What a release in flight is doing, such as "3/7 · Container healthy — gluetun".

  The steps are already in the release and the operator's next question is always which
  one is taking this long — which on a stack release means which MEMBER, since six of the
  seven steps share a label. Falls back to the release's own status once every step is
  done but the saga has not settled.
  """
  def release_progress(%Release{} = release, subjects) do
    steps = Enum.sort_by(release.steps, & &1.position)
    done = Enum.count(steps, &(&1.status in [:completed, :skipped]))

    case next_pending_or_running(steps) do
      nil -> format_status(release.status)
      step -> "#{done}/#{length(steps)} · #{step_headline(step, release, subjects)}"
    end
  end

  def release_progress(_release, _subjects), do: "Working…"

  defp next_pending_or_running(steps) do
    Enum.find(steps, &(&1.status == :running)) || Enum.find(steps, &(&1.status == :pending))
  end

  # What each step MEANS, rather than its type spelled with spaces. The timeline is the
  # one place an operator reads a deploy, and "publish ingress" is the clearest example of
  # why the identifier is not the label: it names the mechanism (attach the workload to
  # the ingress network) while the reader is asking about the outcome, and the outcome it
  # delivers is a precondition of being reachable rather than being reachable — which is
  # what `:verify_public_url` was added to actually assert.
  def humanize_step(:ensure_ingress_proxy), do: "Reverse proxy running"
  def humanize_step(:provision_credentials), do: "Credentials generated"
  def humanize_step(:dependency_container), do: "Dependency container started"
  def humanize_step(:ensure_datastore_grants), do: "Database access granted"
  def humanize_step(:ensure_databases), do: "Databases created"
  def humanize_step(:app_container), do: "Container created"
  def humanize_step(:netns_child_container), do: "Container created in shared network"
  def humanize_step(:await_health), do: "Container healthy"
  def humanize_step(:sync_domain), do: "Domain claimed"
  def humanize_step(:publish_dns), do: "DNS records published"
  def humanize_step(:publish_ingress), do: "Attached to the reverse proxy"
  def humanize_step(:verify_public_url), do: "Answering at its URL"
  def humanize_step(:network), do: "Network created"
  def humanize_step(:backup_verify), do: "Backup verified"
  def humanize_step(:quiesce_old), do: "Existing container paused"
  def humanize_step(:migrate_volume), do: "Data copied"
  def humanize_step(:resume_old), do: "Existing container resumed"
  def humanize_step(:adopt_credentials), do: "Credentials imported"
  def humanize_step(:adopt_volume), do: "Volume adopted"
  def humanize_step(:adopt_container), do: "Container adopted"
  def humanize_step(:verify_integrity), do: "Copied data verified"
  def humanize_step(type), do: type |> to_string() |> String.replace("_", " ")

  # WHICH thing the step acted on. The label says what happened; without this it does not
  # say what it happened TO, and on a stack release that is most of the information.
  #
  # A netns stack deploy plans a step per member: twenty-seven rows reading "Container
  # created", "Container healthy", "Domain claimed", "DNS records published" over and
  # over, with nothing to tell one Media app from the next. Every one of those steps
  # already knows its subject — the planner writes `deployment_id` into the handle, and
  # the handlers write back the `fqdn` and `url` they actually used — so the timeline was
  # dropping information it was holding.
  #
  # Prefers what the step RECORDED over what the row says now: the handle is the fact
  # ("this is the name that was claimed"), the deployment is the intent ("this is the name
  # it would claim today"). They differ exactly when someone has since moved a domain, and
  # in that case the history must keep showing what actually happened. Pending steps have
  # no handle yet and fall back to the row, which is the right guess for work not yet done.
  def step_subject(step, release, subjects) do
    handle = step.resource_handle || %{}
    target = Map.get(subjects, subject_id(handle, release))

    subject_of(step.type, handle, target)
  end

  defp subject_id(%{"deployment_id" => id}, _release) when is_integer(id), do: id

  defp subject_id(%{"deployment_id" => id}, release) when is_binary(id) do
    case Integer.parse(id) do
      {parsed, ""} -> parsed
      _ -> release.deployment_id
    end
  end

  defp subject_id(_handle, release), do: release.deployment_id

  # Traefik is the subject, and there is only one of it — naming it on every release would
  # be noise on the one step that is never ambiguous.
  defp subject_of(:ensure_ingress_proxy, _handle, _target), do: nil

  # The whole point of the step is which namespace the child joined, so name both ends.
  defp subject_of(:netns_child_container, _handle, %{network_parent: donor} = target)
       when not is_nil(donor),
       do: "#{app_name(target)} via #{app_name(donor)}"

  defp subject_of(:sync_domain, handle, target),
    do: handle["fqdn"] || domain_of(target)

  # The count answers the question the plural in "DNS records published" raises, and a
  # deployment with aliases really does publish several.
  defp subject_of(:publish_dns, handle, target) do
    case {handle["fqdn"] || domain_of(target), handle["record_count"]} do
      {nil, _} ->
        nil

      {fqdn, count} when is_integer(count) and count > 0 ->
        "#{fqdn} (#{count} #{pluralize(count, "record")})"

      {fqdn, _} ->
        fqdn
    end
  end

  defp subject_of(:verify_public_url, handle, target),
    do: handle["url"] || domain_of(target)

  defp subject_of(_type, _handle, target), do: app_name(target)

  defp pluralize(1, word), do: word
  defp pluralize(_count, word), do: word <> "s"

  defp app_name(%{app_template: %{name: name}}) when is_binary(name) and name != "", do: name
  defp app_name(%{app_template: %{slug: slug}}) when is_binary(slug) and slug != "", do: slug
  defp app_name(_target), do: nil

  defp domain_of(%{domain: domain}) when is_binary(domain) and domain != "", do: domain
  defp domain_of(_target), do: nil

  # The label an operator reads when a step is called out on its own, away from the
  # timeline — the failure banner and the progress button. Both used to name the step
  # type alone, which on a stack release identifies one of six rows that share it.
  def step_headline(step, release, subjects) do
    case step_subject(step, release, subjects) do
      nil -> humanize_step(step.type)
      subject -> "#{humanize_step(step.type)} — #{subject}"
    end
  end
end
