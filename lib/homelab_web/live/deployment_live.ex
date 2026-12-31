defmodule HomelabWeb.DeploymentLive do
  use HomelabWeb, :live_view

  alias Homelab.Accounts
  alias Homelab.Deployments
  alias Homelab.Deployments.Access
  alias Homelab.Deployments.Environment
  alias Homelab.Deployments.Netns
  alias Homelab.Deployments.Readiness
  alias Homelab.Deployments.Reclaim
  alias Homelab.Deployments.Releases
  alias Homelab.Deployments.SettingsForm
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Deployments.VolumeSpec
  alias Homelab.Catalog.Tags
  alias Homelab.Infrastructure.GpuFacts
  alias Homelab.Networking
  alias Homelab.Orchestrators.DockerSwarm
  alias Homelab.Backups
  alias Homelab.Backups.Keys
  alias Homelab.Backups.Retention
  alias Homelab.Services.BackupScheduler
  alias Homelab.Services.MetricsCollector
  alias Homelab.Storage
  alias Homelab.System.TraefikMetrics
  alias Homelab.Telemetry
  alias HomelabWeb.DeploymentLifecycle
  alias HomelabWeb.RouteAccess

  import HomelabWeb.DeploymentLive.Components, only: [format_status: 1]

  alias HomelabWeb.DeploymentLive.{
    BackupsTab,
    EnvEditor,
    EnvironmentTab,
    LogsTab,
    OverviewTab,
    ReleasesTab,
    SettingsTab,
    TopologyTab,
    TrafficTab,
    VolumesTab
  }

  @tabs ~w(overview settings topology traffic logs environment volumes backups releases)

  @log_poll_interval 3_000

  # Look-back windows the traffic tab offers: {label, minutes}. The same set the
  # telemetry dashboard uses, so a number read on one page means the same thing here.
  @traffic_windows [{"30m", 30}, {"3h", 180}, {"24h", 1440}]

  # The most bars a traffic chart draws. A window holding more samples than this is drawn
  # as time buckets, each the average rate across the samples in it
  # (`Telemetry.bucketed_delta_series/1`); the window's totals still count every sample.
  @traffic_max_points 240

  # Both re-run refusals mean the same thing to the operator: something else is driving
  # a deployment this would touch.
  @release_in_flight_flash "A release is already in flight for this stack. " <>
                             "Wait for it to finish before re-running."

  # What a member may do here: move between tabs and read them, follow and refresh the
  # logs, change the traffic window and re-check the certificate. Every other event
  # starts, stops, re-runs, deletes or backs up the deployment, or opens or drives one
  # of its editors, and is refused to a member however it arrives.
  @member_events ~w(navigate switch_tab set_traffic_window toggle_follow_logs refresh_logs
                    recheck_tls)

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Deployment")
      # Members can open a deployment; controlling and changing it is for administrators,
      # by the predicate the router's RequireAdmin uses.
      |> assign(:admin?, Accounts.admin?(socket.assigns.current_user))
      |> assign(:deployment, nil)
      |> assign(:readiness, [])
      |> assign(:active_tab, "overview")
      |> assign(:tabs, @tabs)
      |> assign(:log_lines, [])
      |> assign(:logs_notice, nil)
      |> assign(:logs_error, nil)
      |> assign(:logs_loading, false)
      |> assign(:follow_logs, false)
      |> assign(:log_timer, nil)
      |> assign(:env_variables, [])
      |> assign(:env_editor, nil)
      |> assign(:env_confirm, nil)
      |> assign(:revealed_env, %{})
      |> assign(:settings_edit_mode, false)
      # The pristine read and the edited one. Everything the tab renders -- the dirty
      # count, the review sheet, the derived summary -- is a comparison of the pair.
      |> assign(:settings_form, %SettingsForm{})
      |> assign(:settings_base, %SettingsForm{})
      |> assign(:settings_review, nil)
      |> assign(:volumes_edit_mode, false)
      |> assign(:volumes_rows, [])
      |> assign(:known_volumes, [])
      |> assign(:known_volumes_error, nil)
      |> assign(:backup_jobs, [])
      |> assign(:backup_mounts, [])
      |> assign(:key_problem, nil)
      |> assign(:gpu_advertised_kinds, unread_gpu_kinds())
      |> assign(:netns_candidates, [])
      |> assign(:netns_donor, nil)
      |> assign(:netns_children, [])
      |> assign(:netns_donor_env, %{})
      |> assign(:version_edit_mode, false)
      |> assign(:version_image, "")
      # :idle | :loading | {:ok, [ImageTag]} | {:error, reason}. A registry that cannot
      # list tags is not an error state — the free-text field is the real control.
      |> assign(:available_tags, :idle)
      |> assign(:show_prereleases, false)
      |> assign(:resource_stats, nil)
      |> assign(:traffic, nil)
      |> assign(:traffic_error, nil)
      |> assign(:traefik_error, nil)
      |> assign(:metrics_collector_error, nil)
      |> assign(:history_error, nil)
      |> assign(:traffic_windows, @traffic_windows)
      |> assign(:traffic_window, 30)
      |> assign(:tenants, [])
      |> assign(:siblings, [])
      |> assign(:releases, [])
      |> assign(:driving_release, nil)
      |> assign(:step_subjects, %{})
      |> assign(:tls, :idle)
      |> DeploymentLifecycle.init()

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    id = String.to_integer(id)

    socket =
      if socket.assigns.deployment && socket.assigns.deployment.id == id do
        socket
      else
        load_deployment(socket, id)
      end

    {:noreply, apply_tab(socket, params["tab"])}
  end

  # Everything a tab switch must NOT redo: the queries, the TLS probe, and the
  # PubSub subscriptions, which would otherwise stack up one duplicate per click.
  defp load_deployment(socket, id) do
    deployment = Deployments.get_deployment!(id)
    tenants = Homelab.Tenants.list_active_tenants()

    siblings = Deployments.list_deployments_for_tenant(deployment.tenant_id)

    socket =
      socket
      |> assign(:deployment, deployment)
      |> assign(:page_title, deployment.app_template.name)
      |> assign(:tenants, tenants)
      |> assign(:siblings, siblings)
      |> assign_releases()
      |> assign_derived()
      |> probe_tls()

    socket =
      if connected?(socket) do
        Phoenix.PubSub.subscribe(Homelab.PubSub, "metrics:update")

        Phoenix.PubSub.subscribe(
          Homelab.PubSub,
          Releases.topic(deployment.id)
        )

        Phoenix.PubSub.subscribe(
          Homelab.PubSub,
          Homelab.Services.DockerEventListener.topic()
        )

        Phoenix.PubSub.subscribe(Homelab.PubSub, Backups.topic(deployment.id))

        socket
        |> load_resource_stats()
        |> load_traffic_stats()
      else
        socket
      end

    socket
  end

  # The tab is a URL parameter, so a deep link, a refresh and the back button all
  # land where they say they do. An unknown or missing tab falls back to overview
  # rather than rendering a page with no visible panel.
  defp apply_tab(socket, tab) when tab in @tabs do
    socket =
      case tab do
        "backups" -> assign_backup_jobs(socket)
        "volumes" -> assign_backup_mounts(socket)
        _ -> socket
      end

    socket =
      if tab == "logs" do
        send(self(), :load_logs)
        assign(socket, :logs_loading, true)
      else
        if socket.assigns.log_timer, do: Process.cancel_timer(socket.assigns.log_timer)

        socket
        |> assign(:follow_logs, false)
        |> assign(:log_timer, nil)
      end

    socket |> assign(:active_tab, tab) |> assign(:revealed_env, %{})
  end

  defp apply_tab(socket, _tab), do: apply_tab(socket, "overview")

  defp assign_backup_jobs(socket) do
    socket
    |> assign(:backup_jobs, Backups.list_backup_jobs_for_deployment(socket.assigns.deployment.id))
    |> assign_backup_schedule()
  end

  # What the Volumes tab says about each mount's backups.
  defp assign_backup_mounts(socket) do
    assign(socket,
      backup_mounts: Backups.mount_coverage(socket.assigns.deployment),
      key_problem: Keys.unconfirmed()
    )
  end

  # The schedule as saved, and the form showing it. The form's time is the schedule's
  # UTC time of day; the page shows and edits it in the viewer's own zone.
  defp assign_backup_schedule(socket) do
    schedule = Backups.get_schedule(socket.assigns.deployment.id)

    params =
      case schedule do
        nil ->
          %{"enabled" => "false", "time_utc" => ""}

        schedule ->
          %{
            "enabled" => to_string(schedule.enabled),
            "time_utc" => Calendar.strftime(schedule.time_of_day, "%H:%M")
          }
      end

    socket
    |> assign(:backup_schedule, schedule)
    |> assign(:backup_schedule_form, to_form(params, as: :schedule))
    |> assign(:backup_keep, Retention.keep_counts())
  end

  defp parse_schedule_time(value) when is_binary(value) do
    case Time.from_iso8601(value <> ":00") do
      {:ok, time} -> {:ok, time}
      {:error, _} -> {:error, "Choose the time of day the backup runs."}
    end
  end

  defp parse_schedule_time(_value), do: {:error, "Choose the time of day the backup runs."}

  # The releases that deployed this deployment, its own and those of another app, newest
  # first. The newest governs its lifecycle: it is the "driving" release.
  defp assign_releases(socket) do
    releases = Releases.list_releases_for_deployment(socket.assigns.deployment.id)

    socket
    |> assign(:releases, releases)
    |> assign(:driving_release, List.first(releases))
    |> assign(:step_subjects, Homelab.Deployments.step_subjects(releases))
  end

  @impl true
  def handle_info({ref, {:tls_probed, result}}, socket) do
    Process.demonitor(ref, [:flush])
    {:noreply, assign(socket, :tls, result)}
  end

  # A crashed probe must not wedge the card on "checking…".
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, socket) do
    case socket.assigns.tls do
      :loading -> {:noreply, assign(socket, :tls, {:error, :probe_crashed})}
      _ -> {:noreply, socket}
    end
  end

  # The broadcast comes from the collector, so it is answering.
  def handle_info({:metrics, metrics}, socket) do
    {:noreply,
     socket
     |> load_resource_stats()
     |> load_traffic_stats(broadcast_scrape(metrics), collector_state(metrics))}
  end

  def handle_info({:deployment_status, deployment_id, _new_status}, socket) do
    if socket.assigns.deployment && socket.assigns.deployment.id == deployment_id do
      {:noreply, refresh_deployment(socket, &assign_derived/1)}
    else
      {:noreply, socket}
    end
  end

  # The app was part of an install that failed, and is deleted.
  def handle_info({:install_undone, reason}, socket) do
    {:noreply, socket |> put_flash(:error, reason) |> push_navigate(to: ~p"/catalog")}
  end

  def handle_info(
        {:release_updated, _release_deployment_id},
        %{assigns: %{deployment: nil}} = socket
      ),
      do: {:noreply, socket}

  def handle_info({:release_updated, _release_deployment_id}, socket) do
    # This deployment's topic carries every release that deploys it, so any update is
    # relevant: refresh the deployment row and its releases together.
    {:noreply, refresh_deployment(socket, &(&1 |> assign_releases() |> assign_derived()))}
  end

  # The topic is this deployment's alone. The runs and the mounts are re-read only while the
  # tab that shows them is open; opening it reads them afresh. A run changes both: it
  # records what it found behind each mount, and which of them its archive holds.
  def handle_info(
        {:backup_job_changed, _deployment_id},
        %{assigns: %{active_tab: "backups"}} = socket
      ),
      do: {:noreply, assign_backup_jobs(socket)}

  def handle_info({changed, _deployment_id}, %{assigns: %{active_tab: "volumes"}} = socket)
      when changed in [:backup_job_changed, :backup_mounts_changed],
      do: {:noreply, assign_backup_mounts(socket)}

  def handle_info({changed, _deployment_id}, socket)
      when changed in [:backup_job_changed, :backup_mounts_changed],
      do: {:noreply, socket}

  def handle_info(
        {:backup_schedule_changed, _deployment_id},
        %{assigns: %{active_tab: "backups"}} = socket
      ),
      do: {:noreply, assign_backup_schedule(socket)}

  def handle_info({:backup_schedule_changed, _deployment_id}, socket), do: {:noreply, socket}

  def handle_info(:poll_logs, socket) do
    socket =
      if socket.assigns.follow_logs && socket.assigns.deployment.external_id do
        timer = Process.send_after(self(), :poll_logs, @log_poll_interval)

        socket
        |> fetch_logs(socket.assigns.deployment.external_id)
        |> assign(:log_timer, timer)
      else
        assign(socket, :log_timer, nil)
      end

    {:noreply, socket}
  end

  def handle_info(:load_logs, socket) do
    deployment = socket.assigns.deployment

    socket =
      if deployment.external_id do
        fetch_logs(socket, deployment.external_id)
      else
        socket
        |> assign(:log_lines, [])
        |> assign(:logs_error, nil)
        |> assign(:logs_notice, no_container_notice(deployment))
      end

    {:noreply, assign(socket, :logs_loading, false)}
  end

  # A failed fetch keeps the lines already on screen, and the error says they are old.
  defp fetch_logs(socket, external_id) do
    socket = assign(socket, :logs_notice, nil)

    case Homelab.Config.orchestrator().logs(external_id, tail: LogsTab.tail_lines()) do
      {:ok, lines} ->
        socket
        |> assign(:log_lines, lines)
        |> assign(:logs_error, nil)

      {:error, reason} ->
        assign(socket, :logs_error, inspect(reason, limit: 20, printable_limit: 500))
    end
  end

  defp no_container_notice(%{status: :failed, error_message: message}) when is_binary(message),
    do: "Deployment failed before container started:\n\n#{message}"

  defp no_container_notice(%{status: :pending}),
    do: "Deployment is pending — waiting for container to start."

  defp no_container_notice(%{status: :deploying}), do: "Container is starting up..."
  defp no_container_notice(_), do: "No container associated with this deployment."

  @impl true
  def handle_async(:available_tags, {:ok, result}, socket) do
    {:noreply, assign(socket, :available_tags, result)}
  end

  # A registry that crashes the fetch must not wedge the picker on "loading…" — the
  # free-text field beside it still works.
  def handle_async(:available_tags, {:exit, reason}, socket) do
    {:noreply, assign(socket, :available_tags, {:error, {:exit, reason}})}
  end

  def handle_async({DeploymentLifecycle, id} = key, result, socket) do
    socket = DeploymentLifecycle.finish(socket, key, result)

    if socket.assigns.deployment.id == id do
      {:noreply,
       socket
       |> assign(:deployment, Deployments.get_deployment!(id))
       |> assign_releases()
       |> assign_derived()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event(event, _params, %{assigns: %{admin?: false}} = socket)
      when event not in @member_events do
    {:noreply,
     put_flash(socket, :error, "Only an administrator can change or control a deployment.")}
  end

  def handle_event("navigate", %{"to" => path}, socket) do
    {:noreply, push_navigate(socket, to: path)}
  end

  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    {:noreply,
     push_patch(socket, to: ~p"/deployments/#{socket.assigns.deployment.id}?tab=#{tab}")}
  end

  def handle_event("set_traffic_window", %{"minutes" => minutes}, socket) do
    socket = assign(socket, :traffic_window, String.to_integer(minutes))
    {:noreply, load_traffic_stats(socket)}
  end

  def handle_event("toggle_follow_logs", _params, socket) do
    new_follow = !socket.assigns.follow_logs

    socket =
      if new_follow do
        timer = Process.send_after(self(), :poll_logs, @log_poll_interval)

        socket
        |> assign(:follow_logs, true)
        |> assign(:log_timer, timer)
      else
        if socket.assigns.log_timer, do: Process.cancel_timer(socket.assigns.log_timer)

        socket
        |> assign(:follow_logs, false)
        |> assign(:log_timer, nil)
      end

    {:noreply, socket}
  end

  def handle_event("refresh_logs", _params, socket) do
    send(self(), :load_logs)
    {:noreply, assign(socket, :logs_loading, true)}
  end

  # --- Environment ---

  def handle_event("toggle_saved_env", %{"key" => key}, socket) do
    %{revealed_env: revealed, env_variables: variables, deployment: deployment} = socket.assigns

    if is_map_key(revealed, key) do
      {:noreply, assign(socket, :revealed_env, Map.delete(revealed, key))}
    else
      with %{} = row <- Enum.find(variables, &(&1.key == key)),
           {:ok, value} <- Environment.reveal(deployment, row) do
        {:noreply, assign(socket, :revealed_env, Map.put(revealed, key, value))}
      else
        reason -> {:noreply, put_flash(socket, :error, reveal_error(reason))}
      end
    end
  end

  def handle_event("start_env_edit", _params, socket) do
    {:noreply,
     socket
     |> assign(:env_editor, EnvEditor.open(socket.assigns.env_variables))
     |> assign(:revealed_env, %{})}
  end

  def handle_event("cancel_env_edit", _params, socket), do: {:noreply, close_env_editor(socket)}

  # Every other event is one of the open editor's.
  def handle_event(event, _params, %{assigns: %{env_editor: nil}} = socket)
      when event in ~w(env_change add_env_var remove_env_var unlock_env_var confirm_env
                       cancel_env_confirm toggle_env_visibility toggle_env_secret save_env),
      do: {:noreply, socket}

  # The rows follow the typing, so adding or removing one does not discard edits.
  def handle_event("env_change", params, socket) do
    {:noreply, update(socket, :env_editor, &EnvEditor.type(&1, params["env"] || %{}))}
  end

  def handle_event("add_env_var", _params, socket),
    do: {:noreply, update(socket, :env_editor, &EnvEditor.add/1)}

  def handle_event("remove_env_var", %{"id" => id}, socket) do
    {:noreply, unlocked(socket, String.to_integer(id), "Remove", &EnvEditor.remove/2)}
  end

  def handle_event("unlock_env_var", %{"id" => id}, socket) do
    {:noreply, unlocked(socket, String.to_integer(id), "Change", &EnvEditor.unlock/2)}
  end

  def handle_event("confirm_env", _params, %{assigns: %{env_confirm: %{} = confirm}} = socket) do
    {:noreply,
     socket
     |> update(:env_editor, &confirm.edit.(&1, confirm.id))
     |> assign(:env_confirm, nil)}
  end

  def handle_event("confirm_env", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_env_confirm", _params, socket),
    do: {:noreply, assign(socket, :env_confirm, nil)}

  def handle_event("toggle_env_secret", %{"id" => id}, socket) do
    {:noreply, update(socket, :env_editor, &EnvEditor.toggle_secret(&1, String.to_integer(id)))}
  end

  def handle_event("toggle_env_visibility", %{"secret" => id}, socket) do
    editor = socket.assigns.env_editor
    id = String.to_integer(id)

    case EnvEditor.get(editor, id) do
      nil ->
        {:noreply, socket}

      %{revealed?: true} ->
        {:noreply, assign(socket, :env_editor, EnvEditor.hide(editor, id))}

      row ->
        with true <- EnvEditor.unknown?(row),
             {:ok, value} <- Environment.reveal(socket.assigns.deployment, row.saved) do
          {:noreply, assign(socket, :env_editor, EnvEditor.show(editor, id, value))}
        else
          false -> {:noreply, assign(socket, :env_editor, EnvEditor.show(editor, id))}
          reason -> {:noreply, put_flash(socket, :error, reveal_error(reason))}
        end
    end
  end

  # A submission carries the form's rows, its marker, or both. One with neither came from a
  # control that is not wired to the form.
  def handle_event("save_env", %{"env" => env}, socket) do
    socket = update(socket, :env_editor, &EnvEditor.type(&1, env))
    save_env(socket, EnvEditor.changes(socket.assigns.env_editor))
  end

  def handle_event("save_env", %{"env_submitted" => "1"}, socket),
    do: save_env(socket, EnvEditor.changes(socket.assigns.env_editor))

  def handle_event("save_env", _params, socket) do
    {:noreply,
     put_flash(socket, :error, "No environment variables were submitted — nothing was changed.")}
  end

  # --- Version ---
  #
  # A separate card and a separate form from the rest of Settings, deliberately. Every
  # other field here is a config tweak; changing the image is the one action that can
  # replace the software the operator's data is sitting under.

  # --- Settings: one editor over the whole configuration ---

  def handle_event("start_settings_edit", _params, socket) do
    deployment = socket.assigns.deployment
    form = SettingsForm.from_deployment(deployment)

    # The registry list and the cluster's GPU kinds are read when the editor OPENS, not
    # on mount: both are only ever needed by this form, and every other tab on the page
    # would otherwise pay for them.
    {:noreply,
     socket
     |> assign(:settings_edit_mode, true)
     |> assign(:settings_form, form)
     |> assign(:settings_base, form)
     |> assign(:settings_review, nil)
     |> assign(:netns_candidates, netns_candidates(deployment))
     |> assign(:gpu_advertised_kinds, advertised_gpu_kinds())
     |> assign(:show_prereleases, Tags.prereleases_by_default?(form.image))
     |> load_available_tags()}
  end

  def handle_event("settings_toggle_prereleases", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_prereleases, !socket.assigns.show_prereleases)
     |> load_available_tags()}
  end

  def handle_event("cancel_settings_edit", _params, socket) do
    {:noreply,
     socket
     |> assign(:settings_edit_mode, false)
     |> assign(:settings_review, nil)
     |> assign(:settings_form, socket.assigns.settings_base)}
  end

  # Every field round-trips through the struct as the operator types. A control whose
  # value is recomputed from the deployment per render reverts under the cursor as soon
  # as anything else is touched, and the save then writes the value they replaced.
  def handle_event("settings_changed", %{"settings" => settings}, socket) do
    {:noreply,
     assign(
       socket,
       :settings_form,
       SettingsForm.from_params(socket.assigns.settings_form, settings)
     )}
  end

  def handle_event("settings_changed", _params, socket), do: {:noreply, socket}

  def handle_event("recheck_tls", _params, socket) do
    {:noreply, probe_tls(socket)}
  end

  def handle_event("settings_add_port", _params, socket) do
    blank = %{
      "internal" => "",
      "external" => "",
      "role" => "other",
      "protocol" => "tcp",
      "description" => "",
      "optional" => false,
      "host_ip" => nil,
      "exposure" => nil
    }

    {:noreply,
     update_settings(socket, fn form ->
       exposure = List.first(SettingsForm.allowed_exposures(form))
       %{form | ports: form.ports ++ [Map.put(blank, "exposure", exposure)]}
     end)}
  end

  def handle_event("settings_remove_port", %{"index" => index}, socket) do
    {:noreply,
     update_settings(socket, fn form ->
       %{form | ports: List.delete_at(form.ports, String.to_integer(index))}
     end)}
  end

  def handle_event("start_volumes_edit", _params, socket) do
    rows = volume_rows(Access.effective_volumes(socket.assigns.deployment))

    # The daemon's volume list is read when the editor OPENS, not on mount: it is only
    # ever needed to suggest names in this one form, and every other tab on the page
    # would pay for it.
    {:noreply,
     socket
     |> assign(:volumes_edit_mode, true)
     |> assign(:volumes_rows, rows)
     |> assign_known_volumes(Storage.volume_names())}
  end

  def handle_event("cancel_volumes_edit", _params, socket) do
    {:noreply,
     socket
     |> assign(:volumes_edit_mode, false)
     |> assign(:volumes_rows, [])}
  end

  # Keep rows in assigns as the user types, so add/remove don't discard edits.
  def handle_event("volumes_changed", %{"volumes" => volumes}, socket) do
    {:noreply, assign(socket, :volumes_rows, volume_rows_from_params(volumes))}
  end

  def handle_event("volumes_changed", _params, socket), do: {:noreply, socket}

  def handle_event("add_volume", _params, socket) do
    blank = %{"container_path" => "", "description" => "", "kind" => "managed"}
    {:noreply, assign(socket, :volumes_rows, socket.assigns.volumes_rows ++ [blank])}
  end

  def handle_event("remove_volume", %{"index" => idx}, socket) do
    rows = List.delete_at(socket.assigns.volumes_rows, String.to_integer(idx))
    {:noreply, assign(socket, :volumes_rows, rows)}
  end

  def handle_event("save_volumes", params, socket) do
    deployment = socket.assigns.deployment

    # `source` is preserved for a named volume, not just a bind: adoption names the
    # volume it moved the data into (PermanentHome), and dropping that name here would
    # make SpecBuilder derive a synthetic one -- mounting an empty volume and orphaning
    # the adopted data. Only a MANAGED row -- one the operator said is named after its
    # mount path -- gets derived, and `VolumeSpec.apply_kind/1` is what clears its source.
    # Which rows borrow their data is decided against what this deployment mounted
    # BEFORE this save, so re-pointing a row at an existing volume marks it while editing
    # any other field leaves the answer alone. The list is read again here, so the answer
    # is the daemon's now; without it the save is refused rather than recording a
    # borrowed volume as owned.
    case Storage.volume_names() do
      {:ok, names} ->
        save_volumes(socket, deployment, params["volumes"], names)

      {:error, reason} ->
        {:noreply,
         socket
         |> assign_known_volumes({:error, reason})
         |> put_flash(:error, Storage.volume_names_error(reason))}
    end
  end

  def handle_event("settings_add_route", _params, socket) do
    form = socket.assigns.settings_form

    # A new row inherits the primary's host and the first proxied port, because the
    # overwhelmingly common second route is another path on the same hostname. Typing
    # the host again for every row is how the old three-editor split felt.
    blank = %{
      "host" => first_route_host(form),
      "path_prefix" => "",
      "port" => default_route_port(form),
      "primary" => form.routes == []
    }

    {:noreply, update_settings(socket, fn form -> %{form | routes: form.routes ++ [blank]} end)}
  end

  def handle_event("settings_remove_route", %{"index" => index}, socket) do
    {:noreply,
     update_settings(socket, fn form ->
       %{form | routes: List.delete_at(form.routes, String.to_integer(index))}
     end)}
  end

  def handle_event("settings_add_tcp_route", _params, socket) do
    form = socket.assigns.settings_form

    # No host is guessed. A TCP route's hostname is a DIFFERENT name from the app's web
    # hostname — reusing it would make the TCP router shadow the website, which the
    # changeset rejects — so an inherited host here would be a suggestion that cannot be
    # saved. The port is the container port the database listens on.
    blank = %{"host" => "", "port" => default_route_port(form), "source_range" => ""}

    {:noreply,
     update_settings(socket, fn form -> %{form | tcp_routes: form.tcp_routes ++ [blank]} end)}
  end

  def handle_event("settings_remove_tcp_route", %{"index" => index}, socket) do
    {:noreply,
     update_settings(socket, fn form ->
       %{form | tcp_routes: List.delete_at(form.tcp_routes, String.to_integer(index))}
     end)}
  end

  def handle_event("settings_add_device", _params, socket) do
    blank = %{"host_path" => "", "container_path" => "", "permissions" => "rwm"}
    {:noreply, update_settings(socket, fn form -> %{form | devices: form.devices ++ [blank]} end)}
  end

  def handle_event("settings_remove_device", %{"index" => index}, socket) do
    {:noreply,
     update_settings(socket, fn form ->
       %{form | devices: List.delete_at(form.devices, String.to_integer(index))}
     end)}
  end

  def handle_event("settings_add_sysctl", _params, socket) do
    blank = %{"key" => "", "value" => ""}
    {:noreply, update_settings(socket, fn form -> %{form | sysctls: form.sysctls ++ [blank]} end)}
  end

  def handle_event("settings_remove_sysctl", %{"index" => index}, socket) do
    {:noreply,
     update_settings(socket, fn form ->
       %{form | sysctls: List.delete_at(form.sysctls, String.to_integer(index))}
     end)}
  end

  def handle_event("settings_add_health_arg", _params, socket) do
    {:noreply, update_health(socket, &(&1 ++ [""]))}
  end

  def handle_event("settings_remove_health_arg", %{"index" => index}, socket) do
    {:noreply, update_health(socket, &List.delete_at(&1, String.to_integer(index)))}
  end

  def handle_event("settings_select_tag", %{"tag" => tag}, socket) do
    image = String.replace(socket.assigns.settings_form.image, ~r/:[^:\/]*$/, "") <> ":" <> tag
    {:noreply, update_settings(socket, fn form -> %{form | image: image} end)}
  end

  def handle_event("settings_discard", _params, socket) do
    {:noreply,
     socket
     |> assign(:settings_form, socket.assigns.settings_base)
     |> assign(:settings_review, nil)}
  end

  # The sheet is opened from the same diff the save bar counts, so the operator reviews
  # the change they were told they had rather than one recomputed on the way in.
  def handle_event("settings_review", _params, socket) do
    diff = SettingsForm.diff(socket.assigns.settings_base, socket.assigns.settings_form)
    {:noreply, assign(socket, :settings_review, diff)}
  end

  def handle_event("settings_close_review", _params, socket) do
    {:noreply, assign(socket, :settings_review, nil)}
  end

  # One save for the whole page. Version, runtime and network used to write three
  # disjoint attr maps through three submits, so an edit that touched two of them
  # recreated the container twice -- and the second recreate raced the first release.
  def handle_event("save_settings", params, socket) do
    deployment = socket.assigns.deployment

    # A submit carries the form; the review sheet's button does not, so it saves what
    # the assigns already hold rather than an empty payload.
    form =
      case params do
        %{"settings" => settings} ->
          SettingsForm.from_params(socket.assigns.settings_form, settings)

        _no_payload ->
          socket.assigns.settings_form
      end

    attrs = SettingsForm.to_attrs(form, deployment)

    # A netns member's route is served by its DONOR's labels, so changing it means
    # re-creating the donor -- which mints a new container id and leaves every OTHER
    # child naming a container that no longer exists. The whole group goes round
    # together; see Deployments.redeploy_netns_stack/1.
    stack? = netns_member?(deployment, attrs.network_parent_id)

    case apply_config(deployment, attrs, stack?) do
      {:ok, updated, _release} ->
        {:noreply,
         socket
         |> assign_applied(updated)
         |> assign(:settings_edit_mode, false)
         |> assign(:settings_review, nil)
         |> put_flash(:info, settings_saved_flash(updated, stack?))}

      {:error, message} ->
        {:noreply,
         socket
         |> assign(:settings_form, form)
         |> assign(:settings_review, nil)
         |> put_flash(:error, message)}
    end
  end

  # Backing a mount up or not is HIAB's own business, so neither of these recreates the app.
  # The announcement each one makes is what re-reads the tab.
  def handle_event("set_mount_backed_up", %{"path" => path, "backed_up" => backed_up}, socket) do
    left_out? = backed_up == "false"

    case Backups.put_left_out(socket.assigns.deployment, path, left_out?) do
      :ok ->
        message =
          if left_out?,
            do: "#{path} is left out of backups from now on.",
            else: "#{path} is in the next backup."

        {:noreply, put_flash(socket, :info, message)}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "This app no longer mounts #{path}.")}
    end
  end

  def handle_event("confirm_mount", %{"path" => path}, socket) do
    case Backups.confirm_mount(socket.assigns.deployment, path) do
      :ok ->
        {:noreply, put_flash(socket, :info, "Saved. Back up again to include it.")}

      # Answered elsewhere, or a backup found what it was missing since the page was drawn.
      {:error, _already_settled} ->
        {:noreply, socket |> assign_backup_mounts() |> put_flash(:info, "Already settled.")}
    end
  end

  def handle_event("trigger_backup", _params, socket) do
    deployment = socket.assigns.deployment

    case Backups.create_backup_job(%{
           deployment_id: deployment.id,
           scheduled_at: DateTime.utc_now()
         }) do
      {:ok, _job} ->
        BackupScheduler.check_now()

        {:noreply,
         socket
         |> put_flash(:info, "Backup triggered.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to create backup job.")}
    end
  end

  # The time arrives as UTC `HH:MM`: the page's time input converts the viewer's local
  # pick before the form submits it.
  def handle_event("save_backup_schedule", %{"schedule" => params}, socket) do
    with {:ok, time} <- parse_schedule_time(params["time_utc"]),
         {:ok, _schedule} <-
           Backups.put_schedule(socket.assigns.deployment.id, %{
             enabled: params["enabled"] == "true",
             time_of_day: time
           }) do
      message =
        if params["enabled"] == "true",
          do: "Daily backups are on.",
          else: "Daily backups are off."

      {:noreply, socket |> assign_backup_schedule() |> put_flash(:info, message)}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The schedule was not saved: #{Homelab.ChangesetErrors.to_sentence(changeset)}"
         )}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("stop", _params, socket),
    do: {:noreply, DeploymentLifecycle.run(socket, socket.assigns.deployment, :stop)}

  def handle_event("start", _params, socket),
    do: {:noreply, DeploymentLifecycle.run(socket, socket.assigns.deployment, :start)}

  def handle_event("restart", _params, socket),
    do: {:noreply, DeploymentLifecycle.run(socket, socket.assigns.deployment, :restart)}

  def handle_event("redeploy", _params, socket) do
    case Deployments.redeploy(socket.assigns.deployment) do
      {:ok, _release} ->
        {:noreply,
         socket
         |> assign_releases()
         |> put_flash(:info, "Re-running the deployment — watch the Releases tab.")}

      {:error, :release_active} ->
        {:noreply, put_flash(socket, :error, @release_in_flight_flash)}

      {:error, {:release_in_flight, _id}} ->
        {:noreply, put_flash(socket, :error, @release_in_flight_flash)}

      {:error, {:moving_to_own_network, _id}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not start a new release: " <> Deployments.moving_message()
         )}

      {:error, {:stranded_on_swarm, _id, _service_id} = reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not start a new release: " <> Reclaim.refusal_message(reason)
         )}

      {:error, {:swarm_check_failed, _reason} = reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not start a new release: " <> Reclaim.refusal_message(reason)
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not start a new release.")}
    end
  end

  def handle_event("delete", _params, socket) do
    case Deployments.destroy_deployment(socket.assigns.deployment) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Deployment deleted.")
         |> push_navigate(to: ~p"/")}

      {:error, {:dns_deletion_failed, failures}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The app was kept, because its DNS records could not be deleted. " <>
             Networking.describe_deletion_failure(failures) <>
             ". To delete the app and leave its records where they are, set that provider to " <>
             "None in Settings › DNS & Domains first."
         )}

      {:error, {:undeploy_failed, _reason}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not remove the container, so the deployment was kept. Retry delete once Docker is reachable."
         )}

      {:error, :held_for_backup} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "A backup or restore of this app is running. Delete it when that is done."
         )}

      {:error, {:moving_to_own_network, _id}} ->
        {:noreply,
         put_flash(socket, :error, "The app was not deleted: " <> Deployments.moving_message())}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to delete deployment.")}
    end
  end

  # The live scrape, preferring the collector's cached one. The collector polls every
  # 10s anyway, so a page load almost always reads it for free. When the collector has
  # no successful scrape to give, or cannot answer at all, Traefik is asked directly, and
  # a collector that cannot answer is reported on the tab: the history stops growing
  # without it.
  defp load_traffic_stats(socket) do
    case MetricsCollector.fetch_latest() do
      {:ok, %{traefik: traefik} = snapshot} when map_size(traefik) > 0 ->
        load_traffic_stats(socket, {:ok, traefik}, collector_state(snapshot))

      {:ok, snapshot} ->
        load_traffic_stats(socket, TraefikMetrics.collect(), collector_state(snapshot))

      {:error, reason} ->
        load_traffic_stats(socket, TraefikMetrics.collect(), %{
          metrics_collector_error: MetricsCollector.error_message(reason),
          history_error: nil
        })
    end
  end

  # What the collector's snapshot says about itself: it answered, and whether it could
  # save the snapshot to the history the window figures are read from. `snapshot` is nil
  # before its first poll.
  defp collector_state(nil), do: %{metrics_collector_error: nil, history_error: nil}

  defp collector_state(snapshot),
    do: %{metrics_collector_error: nil, history_error: Map.get(snapshot, :history_error)}

  # `scrape` is `{:ok, metrics}` with Traefik's whole `/metrics` scrape, keyed by
  # provider-qualified service name, or `{:error, reason}`. It is passed in rather than
  # fetched here so the 10s "metrics:update" broadcast — which already carries it — costs
  # nothing: without that, every open deployment page would fire its own HTTP scrape at
  # Traefik on every tick.
  #
  # The window figures, the charts and which routes Traefik has reported are all read
  # from the metric history, so when that read fails the tab shows the database's error
  # instead of any of them; the next snapshot reads them again. A failed scrape only
  # takes away the counters since Traefik last restarted, which come from the scrape.
  #
  # `collector` is `collector_state/1`'s map, or the collector's own failure.
  defp load_traffic_stats(socket, scrape, collector) do
    routes = SpecBuilder.route_names(socket.assigns.deployment)

    socket
    |> assign_traffic_sources(routes, scrape, collector)
    |> assign_traffic(routes, scrape)
  end

  defp assign_traffic(socket, routes, scrape) do
    assign(socket,
      traffic: build_traffic(routes, scrape, socket.assigns.traffic_window),
      traffic_error: nil
    )
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      assign(socket, traffic: nil, traffic_error: Exception.message(error))
  end

  # A deployment with no routes has no traffic to read, so no source can fail it.
  defp assign_traffic_sources(socket, [], _scrape, _collector),
    do: assign(socket, traefik_error: nil, metrics_collector_error: nil, history_error: nil)

  defp assign_traffic_sources(socket, _routes, scrape, collector) do
    traefik_error =
      case scrape do
        {:ok, _metrics} -> nil
        {:error, reason} -> TraefikMetrics.error_message(reason)
      end

    socket
    |> assign(:traefik_error, traefik_error)
    |> assign(collector)
  end

  defp broadcast_scrape(%{traefik_error: reason}), do: {:error, reason}
  defp broadcast_scrape(%{traefik: traefik}), do: {:ok, traefik}

  defp build_traffic([], _scrape, _minutes), do: nil

  defp build_traffic(routes, scrape, minutes) do
    opts = [minutes: minutes, points: @traffic_max_points]

    recorded = Telemetry.subjects("traefik", "requests_total", minutes: minutes)

    routes =
      Enum.map(routes, fn route ->
        Map.merge(route, %{
          subject: resolve_subject(scrape, recorded, route.name),
          stats: route_stats(scrape, route.name)
        })
      end)

    subjects = routes |> Enum.map(& &1.subject) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    requests = window_deltas(subjects, "requests_total", opts)
    errors = window_deltas(subjects, "error_count", opts)
    bytes_in = window_deltas(subjects, "requests_bytes_total", opts)
    bytes_out = window_deltas(subjects, "responses_bytes_total", opts)
    latency_sum = Telemetry.delta_total(window_deltas(subjects, "duration_seconds_sum", opts))
    latency_count = Telemetry.delta_total(window_deltas(subjects, "duration_count", opts))

    window_requests = Telemetry.delta_total(requests)
    window_errors = Telemetry.delta_total(errors)

    # Elapsed time the samples actually cover, not the nominal window: a page opened
    # five minutes after boot has five minutes of data, and dividing by 30 would
    # under-report the rate sixfold.
    covered_seconds = Enum.reduce(requests, 0, fn point, sum -> sum + (point.seconds || 0) end)

    %{
      routes: routes,
      # The counters since Traefik last restarted, nil when the scrape failed.
      total: if(match?({:ok, _}, scrape), do: TraefikMetrics.merge(Enum.map(routes, & &1.stats))),
      window_minutes: minutes,
      # Charted as rates, not raw increments. An increment is "per sample", and a sample
      # is only ten seconds wide because the collector happens to poll at 10s — a gap in
      # collection would silently change what a point on the chart means.
      requests_series: as_rate(requests),
      errors_series: as_rate(errors),
      bytes_out_series: as_rate(bytes_out),
      window_requests: window_requests,
      window_errors: window_errors,
      window_bytes_in: Telemetry.delta_total(bytes_in),
      window_bytes_out: Telemetry.delta_total(bytes_out),
      window_error_rate: percent_of(window_errors, window_requests),
      window_latency_ms: if(latency_count > 0, do: latency_sum / latency_count * 1000),
      requests_per_minute:
        if(covered_seconds > 0, do: window_requests / covered_seconds * 60, else: 0.0),
      covered_seconds: covered_seconds,
      # No sample carries any counter at all -> nothing has ever been recorded for these
      # routes, which reads differently from "recorded, and it was zero".
      seen?: subjects != []
    }
  end

  # Increments per minute, so every point means the same thing no matter how far apart
  # the samples behind it happened to land. A bucket's rate is its increments over the
  # seconds they span: the average rate across the bucket.
  defp as_rate(deltas) do
    Enum.map(deltas, fn point ->
      seconds = point.seconds || 0

      %{
        recorded_at: point.recorded_at,
        value: if(seconds > 0, do: point.value / seconds * 60, else: 0.0),
        samples: point.samples
      }
    end)
  end

  # A router name is bare (`app-example-com`); Traefik reports and the time-series stores
  # it provider-qualified (`app-example-com@docker`). Prefer the live scrape's spelling,
  # and fall back to the recorded one so the window still renders while Traefik is down.
  defp resolve_subject({:ok, metrics}, recorded, name) do
    List.first(TraefikMetrics.match_keys(metrics, name)) ||
      List.first(TraefikMetrics.match_keys(recorded, name))
  end

  defp resolve_subject({:error, _reason}, recorded, name),
    do: List.first(TraefikMetrics.match_keys(recorded, name))

  defp route_stats({:ok, metrics}, name), do: TraefikMetrics.lookup(metrics, name)
  defp route_stats({:error, _reason}, _name), do: nil

  # One deployment can own several routers, each metered separately. Every router's
  # series is cut into the same time buckets, so they group by bucket into one series for
  # the deployment as a whole: the increments add up, while the time a bucket spans is the
  # same time for each router and is counted once.
  defp window_deltas(subjects, metric, opts) do
    subjects
    |> Enum.flat_map(fn subject ->
      Telemetry.bucketed_delta_series(
        [source: "traefik", subject: subject, metric: metric] ++ opts
      )
    end)
    |> Enum.group_by(& &1.bucket)
    |> Enum.sort_by(fn {bucket, _points} -> bucket end)
    |> Enum.map(fn {_bucket, points} ->
      %{
        recorded_at: points |> Enum.map(& &1.recorded_at) |> Enum.max(DateTime),
        value: Enum.reduce(points, 0, fn point, sum -> sum + point.value end),
        seconds: points |> Enum.map(& &1.seconds) |> Enum.max(),
        samples: points |> Enum.map(& &1.samples) |> Enum.max()
      }
    end)
  end

  # `==` rather than a literal `0` in the head: an idle window totals 0.0, which the
  # pattern `0` does not match.
  defp percent_of(_part, whole) when whole == 0, do: 0.0
  defp percent_of(part, whole), do: part / whole * 100

  defp load_resource_stats(socket) do
    stats =
      if socket.assigns.deployment.external_id do
        case Homelab.Config.orchestrator().stats(socket.assigns.deployment.external_id) do
          {:ok, data} -> data
          {:error, _} -> nil
        end
      else
        nil
      end

    assign(socket, :resource_stats, stats)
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
      <:context :if={@deployment}>
        <.context_bar id="deployment-context" title={@deployment.app_template.name}>
          <:crumb id="deployment-crumb-apps" navigate={openable(@current_user, ~p"/apps")}>
            Apps
          </:crumb>
          <:crumb
            id="deployment-crumb-space"
            navigate={openable(@current_user, ~p"/spaces/#{@deployment.tenant.id}")}
          >
            {@deployment.tenant.name}
          </:crumb>
          <:status>
            <.pill
              id="deployment-status"
              tone={status_tone(@deployment.status)}
              title={DeploymentLifecycle.donor_stop_reason(@deployment, @netns_donor)}
            >
              {format_status(@deployment.status)}
            </.pill>
          </:status>
          <:tab
            :for={tab <- @tabs}
            id={"deployment-tab-#{tab}"}
            current={@active_tab == tab}
            phx-click="switch_tab"
            phx-value-tab={tab}
          >
            {String.capitalize(tab)}
          </:tab>
        </.context_bar>
      </:context>
      <div :if={@deployment}>
        <OverviewTab.tab
          :if={@active_tab == "overview"}
          admin?={@admin?}
          deployment={@deployment}
          driving_release={@driving_release}
          step_subjects={@step_subjects}
          tls={@tls}
          readiness={@readiness}
          resource_stats={@resource_stats}
          lifecycle_pending={@lifecycle_pending}
          netns_donor={@netns_donor}
        />

        <TopologyTab.tab
          :if={@active_tab == "topology"}
          deployment={@deployment}
          siblings={@siblings}
        />

        <TrafficTab.tab
          :if={@active_tab == "traffic"}
          deployment={@deployment}
          traffic={@traffic}
          traffic_error={@traffic_error}
          traefik_error={@traefik_error}
          metrics_collector_error={@metrics_collector_error}
          history_error={@history_error}
          traffic_windows={@traffic_windows}
          traffic_window={@traffic_window}
        />

        <LogsTab.tab
          :if={@active_tab == "logs"}
          follow_logs={@follow_logs}
          logs_loading={@logs_loading}
          logs_error={@logs_error}
          logs_notice={@logs_notice}
          log_lines={@log_lines}
        />

        <SettingsTab.tab
          :if={@active_tab == "settings"}
          admin?={@admin?}
          deployment={@deployment}
          settings_edit_mode={@settings_edit_mode}
          settings_form={@settings_form}
          settings_base={@settings_base}
          settings_review={@settings_review}
          netns_candidates={@netns_candidates}
          gpu_advertised_kinds={@gpu_advertised_kinds}
          available_tags={@available_tags}
          show_prereleases={@show_prereleases}
          netns_donor={@netns_donor}
          netns_children={@netns_children}
          netns_donor_env={@netns_donor_env}
        />

        <EnvironmentTab.tab
          :if={@active_tab == "environment"}
          admin?={@admin?}
          variables={@env_variables}
          revealed={@revealed_env}
          editor={@env_editor}
          confirm={@env_confirm}
        />

        <VolumesTab.tab
          :if={@active_tab == "volumes"}
          admin?={@admin?}
          deployment={@deployment}
          backup_mounts={@backup_mounts}
          key_problem={@key_problem}
          volumes_edit_mode={@volumes_edit_mode}
          volumes_rows={@volumes_rows}
          known_volumes={@known_volumes}
          known_volumes_error={@known_volumes_error}
        />

        <BackupsTab.tab
          :if={@active_tab == "backups"}
          admin?={@admin?}
          jobs={@backup_jobs}
          schedule={@backup_schedule}
          schedule_form={@backup_schedule_form}
          keep={@backup_keep}
        />

        <ReleasesTab.tab
          :if={@active_tab == "releases"}
          admin?={@admin?}
          deployment={@deployment}
          releases={@releases}
          step_subjects={@step_subjects}
        />
      </div>
    </Layouts.app>
    """
  end

  # The tones `status_pill/1` colours each deployment status with.
  defp status_tone(:running), do: "success"
  defp status_tone(:pending), do: "warning"
  defp status_tone(:deploying), do: "info"
  defp status_tone(:failed), do: "error"
  defp status_tone(:stopped), do: "neutral"
  defp status_tone(:removing), do: "error"

  # A crumb's destination, or false (the crumb is text) when the router would refuse
  # this viewer that page.
  defp openable(user, path), do: RouteAccess.can_open?(user, path) && path

  # Everything computed FROM the deployment rather than stored on it. Called from every
  # site that (re)assigns `:deployment`, so a save can never leave the page showing one
  # container's config next to another's derived state.
  defp assign_derived(socket) do
    deployment = socket.assigns.deployment

    socket
    |> assign(:readiness, Readiness.checks(deployment))
    |> assign(:env_variables, Environment.rows(deployment))
    |> assign_settings_form(deployment)
    |> assign_netns(deployment)
    |> refresh_backup_mounts()
  end

  # A save or a deploy can change what the app mounts under an open Volumes tab.
  defp refresh_backup_mounts(%{assigns: %{active_tab: "volumes"}} = socket),
    do: assign_backup_mounts(socket)

  defp refresh_backup_mounts(socket), do: socket

  # Seeded whenever the deployment is (re)loaded, not only on entering edit mode: the
  # Settings tab renders the whole configuration in READ mode too, and a form that only
  # existed while editing is why the page used to show three rows and every screenshot
  # of it was taken mid-edit.
  #
  # An open editor keeps what the operator has typed. A save or an external update
  # re-seeds both copies, which is also what clears the dirty count.
  defp assign_settings_form(%{assigns: %{settings_edit_mode: true}} = socket, deployment) do
    assign(socket, :settings_base, SettingsForm.from_deployment(deployment))
  end

  defp assign_settings_form(socket, deployment) do
    form = SettingsForm.from_deployment(deployment)

    socket
    |> assign(:settings_form, form)
    |> assign(:settings_base, form)
  end

  # What every config save does to the page. `assign_releases/1` is the part that is
  # easy to leave out and the whole reason a save now reads as an event: `plan_release/3`
  # does not broadcast — only `transition_release/4` and `transition_step/4` do — so
  # without this the release exists but the tab keeps saying "No releases yet" until the
  # runner picks the job up. Re-reading here means the card is on screen before the
  # flash has finished animating in.
  defp assign_applied(socket, updated) do
    socket
    |> assign(:deployment, updated)
    |> assign(:settings_edit_mode, false)
    |> assign_derived()
    |> assign_releases()
  end

  defp assign_netns(socket, deployment) do
    children = Netns.children(Deployments.reload_network_children(deployment))
    donor = Netns.donor(deployment)

    socket
    |> assign(:netns_donor, donor)
    |> assign(:netns_children, children)
    # Derived, not typed — which is exactly why it is shown. A 502 through Traefik to a
    # tunneled app is almost always a port missing from FIREWALL_INPUT_PORTS, and
    # nothing in any log says so.
    |> assign(
      :netns_donor_env,
      SpecBuilder.donor_env(deployment, children)
    )
  end

  # Runs `edit` on a row of the environment, or asks first when HIAB set the variable.
  defp unlocked(socket, id, verb, edit) do
    %{env_editor: editor, deployment: deployment} = socket.assigns

    case EnvEditor.get(editor, id) do
      %{locked?: true, saved: %{key: key}} ->
        names = deployment |> Environment.shared_with(key) |> Enum.map(& &1.app_template.name)

        assign(socket, :env_confirm, %{
          id: id,
          key: key,
          verb: verb,
          edit: edit,
          shared_with: names
        })

      _row ->
        assign(socket, :env_editor, edit.(editor, id))
    end
  end

  defp close_env_editor(socket) do
    socket
    |> assign(:env_editor, nil)
    |> assign(:env_confirm, nil)
    |> assign(:revealed_env, %{})
  end

  defp reveal_error({:error, {:undecryptable_env, keys}}),
    do: Environment.describe_unreadable(keys)

  defp reveal_error(_gone), do: "That variable is not there any more."

  defp save_env(socket, []), do: {:noreply, close_env_editor(socket)}

  defp save_env(socket, changes) do
    recreates? = EnvEditor.recreates?(socket.assigns.env_editor)

    case Deployments.update_deployment(socket.assigns.deployment, %{env_changes: changes}) do
      {:ok, updated} ->
        socket = close_env_editor(socket)

        {:noreply,
         if(recreates?, do: deploy_env(socket, updated), else: env_saved(socket, updated))}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, Homelab.ChangesetErrors.to_sentence(changeset))}
    end
  end

  # Marking a variable changes nothing the container is given, so it takes no release.
  defp env_saved(socket, updated),
    do: socket |> assign_applied(updated) |> put_flash(:info, "Environment updated.")

  # The variables are saved either way, so the editor is closed when no release starts too.
  defp deploy_env(socket, updated) do
    case apply_config(updated, %{}) do
      {:ok, updated, _release} ->
        started = release_started_flash(Netns.donor?(updated))
        socket |> assign_applied(updated) |> put_flash(:info, "Environment updated — #{started}")

      {:error, message} ->
        socket |> assign_applied(updated) |> put_flash(:error, message)
    end
  end

  # The one sentence every config save ends with. A save no longer applies anything
  # itself — it plans a release and hands it to `ReleaseRunner` — so the flash points at
  # the place that shows what is actually happening instead of asserting it is done.
  defp release_started_flash(false),
    do: "release started, watch the Releases tab."

  defp release_started_flash(true),
    do: "release started for the whole network group, watch the Releases tab."

  # `start_async` rather than a supervised Task: it is scoped to this LiveView, so a
  # registry that hangs cannot outlive the page that asked, and the result arrives via
  # `handle_async/3` whether the fetch returned or crashed. Same reasoning as the TLS
  # probe's dedicated supervisor — per-open-page UI work must not borrow the bounded
  # worker pool and starve real background jobs — reached a simpler way.
  defp load_available_tags(socket) do
    image = socket.assigns.settings_form.image
    prereleases? = socket.assigns.show_prereleases

    if connected?(socket) and Tags.supported?(image) do
      socket
      |> assign(:available_tags, :loading)
      |> start_async(:available_tags, fn ->
        Tags.available_for(image, prereleases: prereleases?)
      end)
    else
      # Unsupported is not a failure: the free-text field is the real control, and the
      # picker is a convenience on top of it.
      assign(socket, :available_tags, :idle)
    end
  end

  # Persists config attrs then plans a release that applies them to the workload.
  #
  # Returns the reloaded deployment AND the release driving it, because the caller has
  # to say which of the two happened: the save is synchronous and done, the apply is a
  # saga that has only just been enqueued. Every flash on this path used to promise
  # "recreating the container" in the past tense for work that had not started.
  # Every settings edit is the same shape: transform the struct, then settle it against
  # the rules it cannot break, so the page never renders a configuration the save would
  # refuse.
  defp update_settings(socket, fun) do
    assign(socket, :settings_form, SettingsForm.normalize(fun.(socket.assigns.settings_form)))
  end

  defp update_health(socket, fun) do
    update_settings(socket, fn form ->
      %{form | health: Map.update(form.health, "args", [""], fun)}
    end)
  end

  defp first_route_host(%SettingsForm{routes: [%{"host" => host} | _rest]}), do: host
  defp first_route_host(%SettingsForm{}), do: ""

  # The port a new route points at: the first one already proxied, else the first port
  # at all. A route added with no backend is the one mistake this table can silently
  # make, because an empty select posts nothing.
  defp default_route_port(%SettingsForm{ports: ports}) do
    port =
      Enum.find(ports, &(&1["exposure"] == "proxy")) || List.first(ports)

    to_string(port && port["internal"])
  end

  # A GPU's resource kind is a Swarm placement fact; Docker Engine passes the device
  # straight through and has no nodes to ask. Under Swarm the kinds are read from the
  # CLUSTER rather than from our conventions: Swarm matches the kind byte-for-byte
  # against daemon.json, so offering a guess would be offering a task that hangs
  # pending. The result is `{:ok, kinds}` or `{:error, reason}`, and a failed read is
  # shown as one.
  defp advertised_gpu_kinds do
    if swarm?(),
      do: GpuFacts.advertised_kinds(),
      else: :not_swarm
  end

  defp unread_gpu_kinds, do: if(swarm?(), do: :not_read, else: :not_swarm)

  defp swarm?, do: Homelab.Config.orchestrator() == DockerSwarm

  defp apply_config(deployment, attrs, stack? \\ false) do
    with {:ok, updated} <- Deployments.update_deployment(deployment, attrs),
         {:ok, release} <- reconverge(updated, stack?) do
      {:ok, Deployments.get_deployment!(updated.id), release}
    else
      # The changeset's OWN message, not a generic stand-in. Every refusal reachable from
      # this form was written to say what is wrong and what to do instead — `Netns` alone
      # has ten — and collapsing them all to "Could not save the configuration." is why
      # choosing a network container read as a broken feature rather than a refused one.
      {:error, %Ecto.Changeset{} = changeset} ->
        {:error, Homelab.ChangesetErrors.to_sentence(changeset)}

      # The config IS saved — `update_deployment/2` committed before the plan was
      # refused — so this must not read as a failed save, or the operator retypes an
      # edit the row already holds. Both saga entry points can refuse this way, and it
      # is the ordinary outcome of saving twice in a row while the first release runs.
      # A second save normally SUPERSEDES the release still in flight, so reaching here
      # means it was one of the few that cannot be handed over: an import moving data, a
      # rollback undoing itself, or a deploy anchored on another deployment in this
      # stack. The edit is committed either way — say which of the two happened, or the
      # operator retypes something the row already holds.
      {:error, {:release_in_flight, _id}} ->
        {:error,
         "Saved, but not applied yet: this deployment is being driven by a release that " <>
           "cannot be handed over — an import, a rollback, or a deploy anchored on " <>
           "another deployment in its stack. Re-run the deploy once that one finishes."}

      {:error, {:moving_to_own_network, _id}} ->
        {:error, "Saved, but not applied yet: " <> Deployments.moving_message()}

      {:error, {:stranded_on_swarm, _id, _service_id} = reason} ->
        {:error, "Saved, but not applied: " <> Reclaim.refusal_message(reason)}

      {:error, {:swarm_check_failed, _reason} = reason} ->
        {:error, "Saved, but not applied: " <> Reclaim.refusal_message(reason)}

      {:error, :release_active} ->
        {:error,
         "Saved, but not applied yet: a release is already running for this stack. " <>
           "Re-run the deploy once it finishes."}

      {:error, reason} ->
        {:error, "Saved, but the release could not be planned: #{inspect(reason)}"}
    end
  end

  # Both branches plan a release; they differ only in what the release covers.
  #
  # A lone container converges through a release of its own. A network-namespace group
  # cannot: re-creating one member mints a new container id that the others are pinned
  # to, so the group goes round together as one ordered release.
  #
  # The `false` branch used to be `Deployments.recreate_deployment/1`, which deployed
  # imperatively in this process — right result, no release row, so the Releases tab
  # stayed empty for every version bump and every network edit.
  defp reconverge(deployment, true),
    do: Deployments.redeploy_netns_stack(deployment, plan: %{"kind" => "reconfigure"})

  defp reconverge(deployment, false), do: Deployments.reconverge_release(deployment)

  # True when this save touches a network-namespace group at all — either this
  # deployment is joining/leaving one, or it is the donor others are already inside.
  defp netns_member?(deployment, new_parent_id) do
    not is_nil(new_parent_id) or not is_nil(deployment.network_parent_id) or
      Homelab.Deployments.Netns.donor?(deployment)
  end

  # Deployments in the same space that could host this one's network namespace.
  # Excludes itself, anything already inside another namespace (chains are not
  # supported) and host-networked containers (which have no namespace to share).
  defp netns_candidates(deployment) do
    Deployments.list_deployments()
    |> Enum.filter(fn candidate ->
      candidate.id != deployment.id and
        candidate.tenant_id == deployment.tenant_id and
        is_nil(candidate.network_parent_id) and
        not Access.host_network_mode?(candidate)
    end)
    |> Enum.sort_by(& &1.app_template.name)
  end

  # Off-process: the probe is a TLS handshake against a possibly-unreachable host, and
  # the page must not freeze for its timeout. async_nolink so a failed probe cannot take
  # the LiveView down with it.
  defp probe_tls(%{assigns: %{deployment: %{domain: domain}}} = socket)
       when is_binary(domain) and domain != "" do
    if connected?(socket) do
      probe = tls_probe_impl()

      Task.Supervisor.async_nolink(Homelab.TlsProbeSupervisor, fn ->
        {:tls_probed, probe.inspect_domain(domain)}
      end)

      assign(socket, :tls, :loading)
    else
      assign(socket, :tls, :idle)
    end
  end

  # No domain means nothing is served over TLS — there is no certificate to report.
  defp probe_tls(socket), do: assign(socket, :tls, :no_domain)

  # Swappable so tests don't reach out to the real internet on every page mount.
  defp tls_probe_impl,
    do: Application.get_env(:homelab, :tls_probe, Homelab.Networking.TlsProbe)

  # Which radio starts checked: the port Traefik will ACTUALLY forward to. A stored
  defp settings_saved_flash(updated, stack?) do
    base = "Settings saved — #{release_started_flash(stack?)}"

    case guarded_publish_conflicts(updated) do
      [] ->
        base

      [port] ->
        base <>
          " Port #{port} was not published to the host: Traefik routes to it, and this app's" <>
          " access check only runs on the proxy."

      ports ->
        base <>
          " Ports #{Enum.join(ports, ", ")} were not published to the host: Traefik routes to" <>
          " them, and this app's access check only runs on the proxy."
    end
  end

  # The ports the operator asked to publish that `SpecBuilder.build_ports/1` will refuse.
  #
  # The checkbox already blocks the routed port, so in practice this catches the case the
  # editor cannot see live: a port that is the backend of an extra path route or an
  # additional domain. Read off the SAVED deployment, so the routes and hosts are the ones
  # actually stored rather than whatever the form assigns had lagged to, and asked of the
  # same function the spec builder uses so the message can't claim a different rule.
  defp guarded_publish_conflicts(deployment) do
    if Access.protected?(deployment) do
      guarded = SpecBuilder.guarded_backend_ports(deployment)

      deployment
      |> Access.effective_ports()
      |> Enum.filter(&(&1["published"] == true))
      |> Enum.map(&to_string(&1["internal"]))
      |> Enum.filter(&MapSet.member?(guarded, &1))
      |> Enum.uniq()
    else
      []
    end
  end

  # Volume rows, as the Volumes tab holds them. `target` is the shape a spec-built
  # volume carries; `container_path` the shape the template and the override carry.
  # Both go through VolumeSpec. This used to carry its own inference ("a volume with a
  # source is a bind unless it says otherwise") which contradicted SpecBuilder's ("a
  # volume with a source is a VOLUME unless it says otherwise") -- so an adopted named
  # volume displayed as a folder mount, and the two disagreed about what was mounted.
  # `parse_editor_rows` rather than `parse_rows`: the kind the operator picked is carried
  # on the row, not re-derived from the parsed one. A row switched to SHARED has no
  # volume picked yet, and a parsed row with no name is MANAGED — re-deriving would snap
  # the select back under the cursor, before the operator ever reached the list.
  defp volume_rows(volumes), do: volumes |> List.wrap() |> VolumeSpec.parse_editor_rows()

  defp volume_rows_from_params(params), do: VolumeSpec.parse_editor_rows(params)

  defp save_volumes(socket, deployment, rows, existing_names) do
    volumes =
      VolumeSpec.mark_borrowed(
        VolumeSpec.parse(rows),
        Access.effective_volumes(deployment),
        existing_names
      )

    case apply_config(deployment, %{volumes_override: volumes}) do
      {:ok, updated, _release} ->
        {:noreply,
         socket
         |> assign_applied(updated)
         |> assign(:volumes_edit_mode, false)
         |> assign(:volumes_rows, [])
         |> put_flash(:info, "Volumes updated — #{release_started_flash(Netns.donor?(updated))}")}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  # The deployment as it is now, and what `derive` makes of it. One that is deleted by the
  # time its update is read stays as it was: a failed install says so in a message of its own.
  defp refresh_deployment(socket, derive) do
    case Deployments.get_deployment(socket.assigns.deployment.id) do
      {:ok, deployment} -> socket |> assign(:deployment, deployment) |> derive.()
      {:error, :not_found} -> socket
    end
  end

  # The names fill a shared row's picker; the error is shown in the editor instead.
  defp assign_known_volumes(socket, {:ok, names}),
    do: assign(socket, known_volumes: names, known_volumes_error: nil)

  defp assign_known_volumes(socket, {:error, reason}),
    do: assign(socket, known_volumes: [], known_volumes_error: reason)
end
