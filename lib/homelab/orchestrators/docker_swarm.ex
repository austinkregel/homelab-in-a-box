defmodule Homelab.Orchestrators.DockerSwarm do
  @moduledoc """
  Docker Swarm implementation of the Orchestrator behaviour.

  Translates orchestrator-agnostic service specs into Docker Swarm API
  calls. All managed services are labeled with `homelab.managed=true`
  for safe identification during reconciliation.
  """

  @behaviour Homelab.Behaviours.Orchestrator

  alias Homelab.Deployments.Access
  alias Homelab.Deployments.ImageOrigin
  alias Homelab.Docker.Client
  alias Homelab.Docker.Image
  alias Homelab.Docker.LogConfig
  alias Homelab.Docker.LogStream
  alias Homelab.Docker.Network
  alias Homelab.Docker.RegistryAuth
  alias Homelab.Infrastructure.GpuFacts

  # Swarm's task lifecycle, split by what it means for readiness.
  #
  # `starting` is the load-bearing one: Swarm keeps a task there until the container's
  # OWN healthcheck passes, promoting it to `running` only on success. So these states
  # mean "not ready yet, keep waiting" — never "failed" — and conflating the two is what
  # would turn a slow-starting app into a rolled-back deploy.
  @starting_states ~w(new pending assigned accepted preparing ready starting)

  # How a task fails on its own. `complete` is absent deliberately: it is how a one-shot
  # task ends successfully. `shutdown` and `remove` are absent too: that is Swarm
  # stopping a task.
  @failed_states ~w(failed rejected orphaned)

  # Desired states up to `running`: the tasks Swarm still means to run, which its
  # orchestrator groups into slots. A task asked to shut down is on its way out.
  @active_desired_states @starting_states ++ ["running"]

  # How a task ends on its own, as opposed to Swarm shutting it down. Swarm's updater
  # counts each of these as a failed update when it happens to a task it started.
  @ended_states ~w(complete failed rejected orphaned)

  @impl true
  def driver_id, do: "docker_swarm"

  @impl true
  def display_name, do: "Docker Swarm"

  @impl true
  def description, do: "Multi-node clustering with built-in load balancing"

  @impl true
  def deploy(spec) do
    # GPU preflight runs BEFORE the pull: an unschedulable GPU request does not fail in
    # Swarm, it hangs `pending` forever with an empty error field, and we would otherwise
    # spend a multi-gigabyte image pull on a task that can never be placed.
    with :ok <- preflight_gpu(spec),
         :ok <- preflight_devices(spec),
         :ok <- preflight_netns(spec),
         :ok <- preflight_entrypoint(spec),
         # Pull FIRST, then ensure the networks immediately before create — same race
         # DockerEngine.deploy/1 documents: a long image pull leaves a wide window in
         # which a freshly-created (empty) network can be swept by a racing cleanup or
         # prune before anything attaches to it.
         {:ok, image} <- service_image(spec),
         {:ok, spec} <- LogConfig.put(spec),
         :ok <- ensure_networks(spec) do
      auth = registry_auth_opts(spec.image)
      spec = %{spec | image: image}

      case Client.post("/services/create", build_service_create_payload(spec), auth) do
        {:ok, %{"ID" => id}} -> {:ok, id}
        {:ok, body} when is_map(body) -> {:ok, body["ID"] || body["id"]}
        {:error, {:conflict, _}} -> converge_existing(spec, auth)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # The image the service runs, pinned to the digest that was pulled.
  #
  # Swarm does not pin a tag itself: the daemon resolves a service's image to a digest
  # only for API versions below 1.30 (moby daemon/cluster/services.go, CreateService and
  # UpdateService, `queryRegistry`); `docker service create` pins on the client side.
  # Each node otherwise pulls the tag when it starts a task, and gets whatever the
  # registry serves then. A pinned `name:tag@sha256:…` runs the same image on every
  # node, and on every later restart or publish, which post the stored spec again.
  #
  # With an `:image_id` (the release's `:pull_image` step ran `pull/1`) that is the
  # pulled image, without pulling again. Without one, the image is pulled here.
  defp service_image(%{image_id: pulled} = spec) when is_binary(pulled),
    do: pulled_image(spec.image, pulled)

  defp service_image(spec) do
    case pull_image(spec.image, image_source(spec)) do
      {:ok, {:digest, digest}} -> pin(spec.image, digest)
      {:ok, :local} -> {:ok, spec.image}
      {:error, reason} -> {:error, reason}
    end
  end

  # `pulled` is what `pull/1` returned: the pinned reference of an image pulled from a
  # registry, or the id of one that came from none (see `pull/1`). The latter has no
  # digest to pin; the reference must still name that image when the service is posted.
  defp pulled_image(image, "sha256:" <> _ = id) do
    case Image.id(image) do
      {:ok, ^id} -> {:ok, image}
      {:ok, current} -> {:error, {:image_changed_since_pull, image, id, current}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pulled_image(image, pinned) do
    with [_name, digest] <- String.split(pinned, "@", parts: 2),
         {:ok, ^pinned} <- pin(image, digest) do
      {:ok, pinned}
    else
      _ -> {:error, {:spec_image_not_pulled, image, pinned}}
    end
  end

  # `image@digest`. An image that already names a digest keeps it, and must be the one
  # the pull resolved.
  defp pin(image, digest) do
    case String.split(image, "@", parts: 2) do
      [_name] -> {:ok, image <> "@" <> digest}
      [_name, ^digest] -> {:ok, image}
      [_name, named] -> {:error, {:pulled_digest_differs, image, named, digest}}
    end
  end

  # What the service shows as its image: the reference without the digest it was
  # pinned to, which is the image the deployment names.
  defp unpinned(image), do: image |> String.split("@", parts: 2) |> hd()

  defp preflight_gpu(spec) do
    case GpuFacts.preflight_swarm(Map.get(spec, :gpu)) do
      :ok -> :ok
      {:error, {:gpu_check_failed, _reason} = failed} -> {:error, failed}
      {:error, message} -> {:error, {:gpu_unschedulable, message}}
    end
  end

  # `ServiceSpec.ContainerSpec` has NO device field -- the same swarmkit gap that forces
  # a GPU through generic resources (see build_resources/1), and there is no generic-
  # resource equivalent for an arbitrary /dev node. Refuse rather than drop: a service
  # created without the device it asked for STARTS, and only fails later from inside the
  # app ("cannot open /dev/net/tun"), which reads as an app bug rather than a platform
  # one. Capabilities and sysctls, by contrast, Swarm does support (API >= 1.41).
  defp preflight_devices(spec) do
    case Map.get(spec, :devices) do
      devices when is_list(devices) and devices != [] ->
        paths = Enum.map_join(devices, ", ", & &1["host_path"])
        {:error, {:unsupported_on_swarm, :devices, paths}}

      _ ->
        :ok
    end
  end

  # A Swarm task cannot join another container's network namespace: there is no
  # `NetworkMode` on `ContainerSpec` and no `container:<id>` target a task network
  # accepts. `Netns` already refuses to SAVE the setting under Swarm; this catches a
  # deployment configured while the orchestrator was Engine and deployed after a switch.
  defp preflight_netns(spec) do
    if Map.get(spec, :netns_child, false) do
      {:error, {:unsupported_on_swarm, :netns_sharing, spec.network}}
    else
      :ok
    end
  end

  # An emptied entrypoint with no command of its own means "run the image's command
  # without its entrypoint" on the Engine. A service spec cannot say that: an empty
  # ContainerSpec.Command is read as none, so the image's entrypoint would run anyway.
  # See `put_entrypoint_and_command/3` for the case that can be said.
  defp preflight_entrypoint(spec) do
    case {Map.get(spec, :entrypoint), Map.get(spec, :command)} do
      {[], command} when command in [nil, []] ->
        {:error,
         {:unsupported_on_swarm, :cleared_entrypoint,
          "Docker Swarm can't clear an image's entrypoint unless a command is set. " <>
            "Set a command, or deploy on the Docker Engine."}}

      _ ->
        :ok
    end
  end

  # A service by this name already exists — a redeploy, or a re-run of the deploy
  # step. Creating is not the only way to reach the desired state, and bailing out
  # with :already_exists made the step non-idempotent: nothing handled that error, so
  # a redeploy simply failed and the service kept its stale spec (stale labels, stale
  # image). DockerEngine has always converged here by replacing the container; Swarm
  # can do better and roll the new spec onto the existing service in place.
  #
  # Docker accepts a service NAME anywhere it takes an id, so the name from the spec
  # is enough to find it.
  #
  # The deploy returns Swarm's verdict on the update, not just its acceptance: see
  # `await_update/2`.
  defp converge_existing(spec, auth) do
    require Logger
    Logger.info("[DockerSwarm] Service #{spec.service_name} exists — updating it in place")

    with :ok <- post_once(spec, auth) do
      wait = waiting(Map.get(spec, :on_wait))
      verdict = await_update(spec.service_name, wait)
      done_waiting(wait)
      verdict
    end
  end

  # A deploy whose previous version is set aside (`set_aside_record/1`) posts its update
  # once. Swarm keeps one previous spec, the one the latest update replaced, so a deploy
  # run again after a crash must not post a second: that would replace the spec
  # `reinstate/1` has to go back to with the one being tried. When the first update was
  # already posted, what is left is to wait for Swarm's verdict on it.
  defp post_once(%{set_aside: record} = spec, auth) do
    with {:ok, service} <- read_service(spec.service_name) do
      case runs_or_replaced(service, record) do
        :runs -> post_spec(spec.service_name, spec, auth)
        :replaced -> :ok
        :neither -> {:error, {:service_changed_since_set_aside, service["ID"]}}
      end
    end
  end

  defp post_once(spec, auth), do: post_spec(spec.service_name, spec, auth)

  # --- Waiting for Swarm's verdict on an update ---
  #
  # Posting an update resets the service's `UpdateStatus` (swarmkit
  # manager/controlapi/service.go, UpdateService). Swarm's updater then sets it to
  # `updating` and, under `build_update_config/0`, ends it in one of:
  #
  #   * `completed`: Swarm says every task runs the new spec. That is checked against the
  #     service and its tasks before the deploy succeeds (`confirm_completed/3`).
  #   * `rollback_completed`: a new task failed, and Swarm put the previous spec back.
  #     Swarm can write this before the task it put back is running (on docker 27.5.1
  #     that task was still `preparing`), so the deploy waits for that task too
  #     (`await_previous/3`), then fails with why the new one failed.
  #   * `rollback_paused`: the previous spec failed too. Swarm stops there.
  #
  # Any other state ends the deploy with Swarm's state and message, `paused` included.
  #
  # No timer of ours: Swarm's updater waits without a limit for each new task to reach
  # `running` or fail, and counts a task that fails before it ever ran as a failure
  # whatever its age. A healthchecked task stays `starting` until healthy, so a check
  # that never passes ends the update when Docker reports the container unhealthy and
  # the task fails. A task that reaches `running` and then fails counts while the
  # update's Monitor lasts (5s, Swarm's default). The release runner renews its lease
  # while this step waits.
  #
  # Nor does Swarm give up on a task it cannot place. One no node can take (a constraint
  # no node meets, a reservation no node has free) stays `pending` with its `Err` set to
  # "no suitable node (...)", and swarmkit's scheduler queues it again on purpose
  # (manager/scheduler/scheduler.go, noSuitableNode), so the update stays `updating`.
  # Under stop-first the old task is already stopped by then. The deploy keeps waiting,
  # and hands what Swarm says about such a task to the caller's `:on_wait` (see
  # `waiting_note/1`), so the wait is visible while it lasts.
  defp await_update(service, wait) do
    case read_service(service) do
      {:ok, current} -> update_verdict(current, current["UpdateStatus"], wait)
      {:error, reason} -> {:error, {:update_verdict_unknown, service, reason}}
    end
  end

  defp update_verdict(current, %{"State" => "completed"} = status, wait),
    do: confirm_completed(current, status, wait)

  defp update_verdict(%{"ID" => id}, %{"State" => state}, wait)
       when state in ["updating", "rollback_started"],
       do: await_update_again(id, wait)

  defp update_verdict(%{"ID" => id}, %{"State" => "rollback_completed"} = status, wait),
    do: await_previous(id, status, wait)

  defp update_verdict(%{"ID" => id}, %{"State" => state} = status, _wait),
    do: {:error, {:update_not_completed, id, state, status["Message"]}}

  defp update_verdict(%{"ID" => id} = before, nil, wait), do: await_unstarted(id, before, wait)

  defp update_verdict(%{"ID" => id}, status, _wait),
    do: {:error, {:update_not_completed, id, nil, inspect(status)}}

  # No status yet. Either Swarm's updater has not started, or it never will: it sets a
  # status only when some task needs replacing, so a change to the service alone (its
  # labels, or the same spec again) leaves none, for good.
  #
  # The tasks say which: a task needs replacing when it does not run the current spec,
  # or shares its slot with another (swarmkit's isSlotDirty). `_up-to-date` is the
  # filter Docker's CLI uses to follow an update (cli/command/service/progress); it
  # applies the updater's own test, `orchestrator.IsTaskDirty`.
  #
  # The tasks are read before the service is read again. The updater sets the status
  # before it touches any task, so a status still unset on the second read means the
  # tasks were read before the update began.
  defp await_unstarted(id, before, wait) do
    with {:ok, tasks} <- list_tasks(%{"service" => [id]}),
         {:ok, current} <- list_tasks(%{"service" => [id], "_up-to-date" => ["true"]}),
         {:ok, again} <- read_service(id) do
      cond do
        again["UpdateStatus"] != nil or again["Version"] != before["Version"] ->
          update_verdict(again, again["UpdateStatus"], wait)

        nothing_to_replace?(tasks, current) ->
          {:ok, id}

        true ->
          await_update_again(id, wait)
      end
    else
      {:error, reason} -> {:error, {:update_verdict_unknown, id, reason}}
    end
  end

  # `completed` is not taken on its own word.
  #
  # Swarm can write it for an update it rolled back. Its updater rolls back by putting
  # the previous spec in place and clearing `PreviousSpec` (swarmkit
  # manager/orchestrator/update/updater.go, rollbackUpdate), the only code that clears
  # it; posting an update always sets it (manager/controlapi/service.go, UpdateService).
  # The rollback's updater ends it with `completeUpdate`, which writes
  # `rollback_completed`. An updater is started with a copy of the service (`Supervisor`
  # `Update`), and one whose copy was read while the rollback was still
  # `rollback_started` finds every task clean and takes the shortcut at the top of
  # `Run`, which checks the state on that copy. Its `completeUpdate` reads the service
  # again and writes `completed` over any state but `rollback_started`, so over the
  # `rollback_completed` just written. On docker 27.5.1 a failed publish ended that way
  # in 2 runs of 14, the daemon logging "starting rollback" and then "update ...
  # complete" twice, 4ms apart. A `completed` service with no `PreviousSpec` therefore
  # runs the previous spec, and is handled as the rollback it is (`await_previous/3`).
  #
  # Otherwise the service holds the spec this update posted (`confirm_posted/3`).
  defp confirm_completed(%{"ID" => id} = current, status, wait) do
    if current["PreviousSpec"] == nil,
      do: await_previous(id, status, wait),
      else: confirm_posted(current, status, wait)
  end

  # The update succeeds once its tasks show the posted spec running: every slot has a
  # task on the current spec (what `_up-to-date` answers) in `running`, which for a
  # healthchecked task means healthy. A task this update created on that spec that ended
  # instead failed the update after Swarm stopped counting failures (its Monitor
  # window), so Swarm left the failed spec in place, and it is rolled back here
  # (`roll_back/3`).
  defp confirm_posted(%{"ID" => id} = current, status, wait) do
    with {:ok, started_at} <- parse_time(status["StartedAt"]),
         {:ok, up_to_date} <- list_tasks(%{"service" => [id], "_up-to-date" => ["true"]}),
         {:ok, this_update} <- created_since(up_to_date, started_at) do
      cond do
        ended?(this_update) -> roll_back(current, ended(this_update), wait)
        every_slot_running?(up_to_date, replicas(current["Spec"])) -> {:ok, id}
        true -> await_update_again(id, wait)
      end
    else
      {:error, reason} -> {:error, {:update_verdict_unknown, id, reason}}
    end
  end

  # One task per slot that Swarm means to run, each of them `running`.
  defp every_slot_running?(tasks, replicas) do
    active = Enum.filter(tasks, &(&1["DesiredState"] in @active_desired_states))

    length(active) == replicas and Enum.all?(active, &(task_state(&1) == "running")) and
      Enum.all?(Enum.frequencies_by(active, & &1["Slot"]), fn {_slot, n} -> n == 1 end)
  end

  # Swarm's own way back: `rollback=previous` puts `PreviousSpec` in place, marks the
  # update `rollback_started`, and its updater then runs the service's `RollbackConfig`
  # (manager/controlapi/service.go, UpdateService; updater.go, Run): the same stop-first
  # rollback Swarm runs for a failure it counts itself. The body is the current spec only
  # because the daemon validates one; Swarm takes the previous spec instead.
  #
  # `reasons` are why the update failed. The rollback's own tasks give none.
  defp roll_back(%{"ID" => id} = service, reasons, wait) do
    path =
      "/services/#{id}/update?version=#{get_in(service, ["Version", "Index"])}&rollback=previous"

    case Client.post(path, service["Spec"], []) do
      {:ok, _} -> await_rollback(id, reasons, wait)
      {:error, reason} -> {:error, {:rollback_not_started, id, reason, reasons}}
    end
  end

  # The rollback this driver started. Its result is the update's failure either way;
  # what that failure says depends on whether the previous version runs again. The
  # rollback can end `completed` for the reason `confirm_completed/3` gives, so that
  # state is read as the rollback's end too.
  defp await_rollback(id, reasons, wait) do
    case read_service(id) do
      {:ok, %{"UpdateStatus" => %{"State" => "rollback_started"}}} ->
        after_interval(id, wait, &await_rollback(id, reasons, &1))

      {:ok, %{"UpdateStatus" => %{"State" => state} = status}}
      when state in ["rollback_completed", "completed"] ->
        await_restored(id, status, reasons, wait)

      {:ok, %{"UpdateStatus" => %{"State" => state} = status}} ->
        {:error, {:update_not_completed, id, state, status["Message"]}}

      {:ok, service} ->
        {:error, {:update_not_completed, id, nil, inspect(service["UpdateStatus"])}}

      {:error, reason} ->
        {:error, {:update_verdict_unknown, id, reason}}
    end
  end

  defp await_restored(id, status, reasons, wait) do
    with {:ok, started_at} <- parse_time(status["StartedAt"]),
         {:ok, current} <- list_tasks(%{"service" => [id], "_up-to-date" => ["true"]}),
         {:ok, previous} <- created_since(current, started_at),
         {:ok, service} <- read_service(id) do
      cond do
        ended?(previous) ->
          {:error,
           {:previous_not_restored, id, ended(previous), {:update_rolled_back, id, reasons}}}

        every_slot_running?(current, replicas(service["Spec"])) ->
          {:error, {:update_rolled_back, id, reasons}}

        true ->
          after_interval(id, wait, &await_rollback(id, reasons, &1))
      end
    else
      {:error, reason} -> {:error, {:update_verdict_unknown, id, reason}}
    end
  end

  defp nothing_to_replace?(tasks, current) do
    current_ids = MapSet.new(current, & &1["ID"])
    active = Enum.filter(tasks, &(&1["DesiredState"] in @active_desired_states))

    Enum.all?(active, &MapSet.member?(current_ids, &1["ID"])) and
      Enum.all?(Enum.frequencies_by(active, & &1["Slot"]), fn {_slot, n} -> n == 1 end)
  end

  # Swarm has put the previous spec back. The deploy fails either way; what it reports
  # depends on whether the previous version is running again.
  #
  # Only tasks created since the update started count: task history keeps older ones.
  # Of those, the ones on the current spec are the previous version's; the others are
  # the update's, and the ones that ended are why Swarm rolled back. Swarm replaces the
  # rollback message with "rollback completed", so the reason is read off the tasks.
  defp await_previous(id, status, wait) do
    with {:ok, started_at} <- parse_time(status["StartedAt"]),
         {:ok, tasks} <- list_tasks(%{"service" => [id]}),
         {:ok, current} <- list_tasks(%{"service" => [id], "_up-to-date" => ["true"]}),
         {:ok, this_update} <- created_since(tasks, started_at) do
      current_ids = MapSet.new(current, & &1["ID"])

      {previous, replacement} =
        Enum.split_with(this_update, &MapSet.member?(current_ids, &1["ID"]))

      previous_running = Enum.filter(current, &(&1["DesiredState"] == "running"))

      cond do
        ended?(previous) ->
          rolled_back = {:update_rolled_back, id, ended(replacement)}
          {:error, {:previous_not_restored, id, ended(previous), rolled_back}}

        previous_running != [] and Enum.all?(previous_running, &(task_state(&1) == "running")) ->
          {:error, {:update_rolled_back, id, ended(replacement)}}

        true ->
          await_update_again(id, wait)
      end
    else
      {:error, reason} -> {:error, {:update_verdict_unknown, id, reason}}
    end
  end

  defp ended?(tasks), do: Enum.any?(tasks, &(task_state(&1) in @ended_states))

  # Tasks that stopped on their own, each with what Swarm says about why. `shutdown` is
  # absent: that is Swarm stopping a task, which is how the update and the rollback
  # retire one.
  defp ended(tasks) do
    for task <- tasks, task_state(task) in @ended_states do
      status = task["Status"] || %{}
      "#{task["ID"]}: #{task_state(task)}: #{status["Err"] || status["Message"]}" <> health(task)
    end
  end

  # A task that Swarm stopped because its container went unhealthy, and whose process
  # then exited 0, ends `complete` with the message "finished" and no error: the daemon's
  # executor attaches the health failure only to a non-zero exit (moby
  # daemon/cluster/executor/container/controller.go, Start and Wait). The container
  # keeps its health record, so the reason is read from there.
  defp health(%{"Status" => %{"State" => "complete"} = status}) do
    case get_in(status, ["ContainerStatus", "ContainerID"]) do
      id when is_binary(id) and id != "" -> container_health(id)
      _ -> "; health not readable: the task names no container"
    end
  end

  defp health(_task), do: ""

  defp container_health(container_id) do
    case Client.get("/containers/#{container_id}/json") do
      {:ok, %{"State" => %{"Health" => %{"Status" => "unhealthy"} = health}}} ->
        "; container unhealthy: " <> last_check(health)

      {:ok, %{"State" => _}} ->
        ""

      {:ok, other} ->
        "; health not readable: #{inspect(other)}"

      {:error, reason} ->
        "; health not readable: #{inspect(reason)}"
    end
  end

  defp last_check(%{"FailingStreak" => streak, "Log" => [_ | _] = log}) do
    last = List.last(log)
    output = String.trim(last["Output"] || "")
    tail = if output == "", do: "", else: ": #{output}"
    "#{streak} failed checks in a row, the last exited #{last["ExitCode"]}#{tail}"
  end

  defp last_check(health), do: inspect(health)

  # Both times come from the manager's clock.
  defp created_since(tasks, started_at) do
    Enum.reduce_while(tasks, {:ok, []}, fn task, {:ok, acc} ->
      case parse_time(task["CreatedAt"]) do
        {:ok, created_at} -> {:cont, {:ok, acc ++ since(task, created_at, started_at)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp since(task, created_at, started_at) do
    if DateTime.compare(created_at, started_at) == :lt, do: [], else: [task]
  end

  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _offset} -> {:ok, time}
      {:error, reason} -> {:error, {:unreadable_time, value, reason}}
    end
  end

  defp parse_time(value), do: {:error, {:unreadable_time, value, :missing}}

  defp read_service(service) do
    case Client.get("/services/#{service}") do
      {:ok, %{"ID" => id} = current} when is_binary(id) -> {:ok, current}
      {:ok, other} -> {:error, {:unexpected_inspect_body, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp list_tasks(filters) do
    case Client.get("/tasks?filters=#{URI.encode(Jason.encode!(filters))}") do
      {:ok, tasks} when is_list(tasks) -> {:ok, tasks}
      {:ok, other} -> {:error, {:unexpected_tasks_body, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp await_update_again(id, wait), do: after_interval(id, wait, &await_update(id, &1))

  # Reads the service again (`next`) after the interval the release's AwaitHealth step
  # polls at.
  defp after_interval(id, wait, next) do
    case report_waiting(id, wait) do
      {:ok, wait} ->
        Process.sleep(Application.get_env(:homelab, :await_health_interval_ms, 3_000))
        next.(wait)

      {:error, reason} ->
        {:error, {:update_verdict_unknown, id, reason}}
    end
  end

  # `on_wait` is called with what Swarm says is holding the update up, each time that
  # changes, and with nil once nothing is; `done_waiting/1` calls it with nil when the
  # wait ends.
  defp waiting(on_wait) when is_function(on_wait, 1), do: %{report: on_wait, note: nil}
  defp waiting(nil), do: %{report: nil, note: nil}

  defp done_waiting(%{report: nil}), do: :ok
  defp done_waiting(%{report: report}), do: report.(nil)

  defp report_waiting(_id, %{report: nil} = wait), do: {:ok, wait}

  defp report_waiting(id, %{report: report, note: last} = wait) do
    with {:ok, tasks} <- list_tasks(%{"service" => [id]}) do
      note = waiting_note(tasks)
      if note != last, do: report.(note)
      {:ok, %{wait | note: note}}
    end
  end

  # A task Swarm means to run that is still `pending` with an error has not been placed
  # on any node, and Swarm says why in `Err`.
  defp waiting_note(tasks) do
    active = Enum.filter(tasks, &(&1["DesiredState"] in @active_desired_states))

    unplaced =
      for %{"Status" => %{"State" => "pending", "Err" => err}} = task <- active,
          is_binary(err) and err != "",
          do: "#{task["ID"]}: #{err}"

    cond do
      unplaced == [] ->
        nil

      Enum.any?(active, &(task_state(&1) == "running")) ->
        "Docker Swarm cannot place a task yet (#{Enum.join(unplaced, "; ")})."

      true ->
        "Docker Swarm cannot place a task yet (#{Enum.join(unplaced, "; ")}). " <>
          "No task of this app is running until a node can take it."
    end
  end

  # Every network named in the service payload must already exist as an overlay:
  # Swarm will not create one implicitly, and it rejects a local bridge outright
  # ("cannot be used with services"). `build_networks/1` decides which ones the
  # service attaches to, so ensure exactly that set.
  defp ensure_networks(spec) do
    spec
    |> build_networks()
    |> Enum.map(& &1["Target"])
    |> Enum.reduce_while(:ok, fn network, :ok ->
      case Network.ensure_for_workload(network) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # For private (self-hosted registry) images, attach X-Registry-Auth so Swarm
  # distributes the credentials to worker nodes (the `--with-registry-auth`
  # equivalent). Public images get no header.
  defp registry_auth_opts(image), do: RegistryAuth.request_opts(image)

  # Swarm's restart vocabulary is narrower than Engine's: `none` / `on-failure` / `any`.
  #
  # `unless-stopped` has no Swarm equivalent and maps to `any`. The distinction is
  # meaningless here anyway — "unless the OPERATOR stopped it" is an Engine concept, and
  # under Swarm stopping a service means scaling it to zero or removing it, which the
  # manager already honours without a restart condition to say so.
  #
  # `MaxAttempts` is only meaningful for `on-failure`; unbounded is the point of `any`.
  # A restart of the daemon counts as an attempt: Swarm finds the task's container gone and
  # starts another, so an `on-failure` service stays down after the fourth.
  defp build_restart_policy(spec) do
    case Map.get(spec, :restart_policy) || Access.default_restart_policy() do
      "on-failure" ->
        %{"Condition" => "on-failure", "MaxAttempts" => 3, "Delay" => 5_000_000_000}

      "no" ->
        %{"Condition" => "none"}

      policy when policy in ["always", "unless-stopped"] ->
        %{"Condition" => "any", "Delay" => 5_000_000_000}
    end
  end

  # What a release deploys later (`:image_id`, see `service_image/1`): for an image pulled
  # from a registry, the reference pinned to the digest this pull resolved, which is the
  # one the daemon records for it (moby distribution/pull_v2.go and
  # daemon/containerd/image_pull.go both report it as "Digest: …"). An image no registry
  # serves (a local build, or a host-only image whose pull failed) has no digest, and
  # is named by its id on this host.
  @impl true
  def pull(spec) do
    case pull_image(spec.image, image_source(spec)) do
      {:ok, {:digest, digest}} -> pin(spec.image, digest)
      {:ok, :local} -> Image.id(spec.image)
      {:error, reason} -> {:error, reason}
    end
  end

  # See DockerEngine.image_source/1: absent means `:registry`, so a spec that does not
  # say fails closed rather than silently running whatever is in the local store.
  defp image_source(spec), do: Map.get(spec, :image_source, :registry)

  # Images built in the Workbench without the self-hosted registry live only in the
  # local image store and have no registry to pull from, so skip the pull for the
  # local-build namespace.
  defp pull_image("homelab-built/" <> _ = image, _source) do
    require Logger
    Logger.info("[DockerSwarm] Using locally-built image #{image} (skipping pull)")
    {:ok, :local}
  end

  # `{:ok, {:digest, digest}}` with the digest the pull reported, `{:ok, :local}` for an
  # image the host holds and no registry serves (`ImageOrigin.after_failed_pull/4`).
  defp pull_image(image, source) do
    require Logger
    Logger.info("[DockerSwarm] Pulling image #{image}...")
    ref = make_ref()
    on_event = &report_digest(ref, &1)

    case Client.post_stream(
           "/images/create?fromImage=#{URI.encode(image)}",
           [on_event: on_event] ++ registry_auth_opts(image)
         ) do
      :ok ->
        Logger.info("[DockerSwarm] Image #{image} pulled successfully")
        pulled_digest(image, ref)

      {:error, reason} ->
        with :ok <- ImageOrigin.after_failed_pull(image, source, reason, "[DockerSwarm]"),
             do: {:ok, :local}
    end
  end

  defp report_digest(ref, %{"status" => "Digest: " <> digest}),
    do: send(self(), {:pulled_digest, ref, digest})

  defp report_digest(_ref, _event), do: :ok

  # The pull reports the digest once, before its stream ends.
  defp pulled_digest(image, ref) do
    case collect_digests(ref, []) do
      [digest] -> {:ok, {:digest, digest}}
      [] -> {:error, {:pull_reported_no_digest, image}}
      digests -> {:error, {:pull_reported_digests, image, digests}}
    end
  end

  defp collect_digests(ref, acc) do
    receive do
      {:pulled_digest, ^ref, digest} -> collect_digests(ref, Enum.uniq(acc ++ [digest]))
    after
      0 -> acc
    end
  end

  # A service created before images were pinned names a tag alone, and so does one whose
  # image no registry serves. The image the host holds under the tag is what is known
  # about it.
  @impl true
  def running_image(service_id, image) do
    with {:ok, service} <- read_service(service_id),
         {:ok, spec} <- service_spec(service) do
      running = get_in(spec, ["TaskTemplate", "ContainerSpec", "Image"]) || ""

      cond do
        String.contains?(running, "@") and image in [running, unpinned(running)] -> {:ok, running}
        running == image -> image_held(image)
        true -> :other_image
      end
    else
      {:error, {:not_found, _}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp image_held(image) do
    case Image.id(image) do
      {:ok, id} -> {:ok, id}
      {:error, {:image_not_on_host, _image, {:not_found, _}}} -> :other_image
      {:error, reason} -> {:error, reason}
    end
  end

  # --- Setting a service aside ---
  #
  # Swarm keeps the spec the latest update replaced (`PreviousSpec`) and can put it back,
  # so the previous version needs no copy of its own. The record says which spec that has
  # to be, as a digest: a spec carries the app's secrets, and the record is stored on the
  # release.

  @impl true
  def set_aside_record(service_id) do
    with {:ok, %{"ID" => id} = service} <- read_service(service_id),
         {:ok, spec} <- service_spec(service) do
      {:ok, %{"id" => id, "name" => spec["Name"], "spec_sha256" => spec_sha256(spec)}}
    else
      {:error, {:not_found, _}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def set_aside(_record), do: :ok

  @impl true
  def reinstate(%{"id" => id} = record) do
    with {:ok, service} <- read_service(id),
         :ok <- remove_created(Map.get(record, "created", []), service),
         :ok <- restore(service, runs_or_replaced(service, record)) do
      :ok
    else
      {:error, reason} -> {:error, {:not_reinstated, id, reason}}
    end
  end

  # A service cannot be renamed, so a deploy after the slug its name is made of was changed
  # creates another one beside it.
  defp remove_created(refs, %{"ID" => id} = service) do
    Enum.reduce_while(refs, :ok, fn ref, :ok ->
      with {:ok, %{"ID" => created} = other} when created != id <- read_service(ref),
           true <- service_deployment(other) == service_deployment(service),
           :ok <- undeploy(created) do
        {:cont, :ok}
      else
        {:ok, _itself} -> {:cont, :ok}
        false -> {:cont, :ok}
        {:error, {:not_found, _}} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp service_deployment(service),
    do: get_in(service, ["Spec", "Labels", "homelab.deployment_id"])

  defp restore(_service, :runs), do: :ok
  defp restore(_service, :neither), do: {:error, :previous_spec_gone}

  defp restore(service, :replaced) do
    case roll_back(service, :release_rolled_back, waiting(nil)) do
      {:error, {:update_rolled_back, _id, _reasons}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def remove_set_aside(_record), do: :ok

  # Whether the service runs the spec `record` names, has replaced it with its latest
  # update, or neither.
  defp runs_or_replaced(service, %{"spec_sha256" => digest}) do
    cond do
      spec_sha256(service["Spec"]) == digest -> :runs
      spec_sha256(service["PreviousSpec"]) == digest -> :replaced
      true -> :neither
    end
  end

  defp spec_sha256(spec) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(spec, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  @impl true
  def undeploy(service_id) do
    case Client.delete("/services/#{service_id}") do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  # A Swarm task's networks are part of its SPEC, so attaching or detaching one means a
  # service update — there is no runtime connect/disconnect the way there is for a plain
  # container. The update rolls the tasks, which is the cost of severing a route here.
  def publish(service_id, network) when is_binary(service_id) and is_binary(network) do
    set_routing_network(service_id, network, true)
  end

  def publish(_service_id, _network), do: :ok

  @impl true
  def unpublish(service_id, network) when is_binary(service_id) and is_binary(network) do
    set_routing_network(service_id, network, false)
  end

  def unpublish(_service_id, _network), do: :ok

  # Swarm stores a service's networks by ID, whatever name they were posted under, so the
  # network is looked up by name and its ID compared. A service already in the wanted
  # state gets no update: every update replaces its task, stopping the running one first.
  #
  # An attachment listed more than once (posted under its name while already attached by
  # ID) is folded into one, so the next publish or unpublish of an affected service
  # cleans it up.
  #
  # Returns Swarm's verdict on the update, like a deploy (`await_update/2`).
  defp set_routing_network(service_id, network, attached?) do
    with {:ok, service} <- read_service(service_id),
         {:ok, spec} <- service_spec(service),
         {:ok, network_id} <- network_id(network, attached?) do
      networks = get_in(spec, ["TaskTemplate", "Networks"]) || []
      wanted = wanted_networks(networks, network_id, attached?)

      if wanted == networks,
        do: :ok,
        else: apply_networks(service, spec, wanted)
    else
      {:error, {:not_found, _}} -> :ok
      :not_attachable -> :ok
      {:error, reason} -> {:error, {:ingress_update_failed, service_id, reason}}
    end
  end

  defp service_spec(%{"Spec" => spec}) when is_map(spec), do: {:ok, spec}
  defp service_spec(service), do: {:error, {:malformed_service, service}}

  # A network that does not exist has nothing attached to it, so there is nothing to
  # detach from it. Attaching to one is an error.
  defp network_id(network, attached?) do
    case Client.get("/networks/#{URI.encode(network)}") do
      {:ok, %{"Id" => id}} when is_binary(id) -> {:ok, id}
      {:ok, other} -> {:error, {:unexpected_network_body, network, other}}
      {:error, {:not_found, _}} when not attached? -> :not_attachable
      {:error, {:not_found, _}} -> {:error, {:network_not_found, network}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp wanted_networks(networks, network_id, attached?) do
    others =
      networks
      |> Enum.uniq_by(& &1["Target"])
      |> Enum.reject(&(&1["Target"] == network_id))

    cond do
      not attached? -> others
      Enum.any?(networks, &(&1["Target"] == network_id)) -> Enum.uniq_by(networks, & &1["Target"])
      true -> others ++ [%{"Target" => network_id}]
    end
  end

  defp apply_networks(%{"ID" => id} = service, spec, networks) do
    spec
    |> put_in(["TaskTemplate", "Networks"], networks)
    |> post_update(service)
    |> case do
      :ok -> await_update(id, waiting(nil))
      {:error, reason} -> {:error, reason}
    end
    |> case do
      {:ok, _id} -> :ok
      {:error, reason} -> {:error, {:ingress_update_failed, id, reason}}
    end
  end

  # Every update this driver posts carries the current update and rollback settings, so
  # a service created before them is brought onto them by its next update of any kind.
  defp post_update(spec, %{"ID" => id} = service, opts \\ []) do
    body =
      spec
      |> Map.put("UpdateConfig", build_update_config())
      |> Map.put("RollbackConfig", build_rollback_config())

    case Client.post(
           "/services/#{id}/update?version=#{get_in(service, ["Version", "Index"])}",
           body,
           opts
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp post_spec(service_id, spec, auth) do
    with :ok <- preflight_entrypoint(spec),
         {:ok, existing} <- read_service(service_id) do
      spec
      |> build_service_update_payload()
      |> post_update(existing, auth)
    end
  end

  # A restart is an update that changes only `ForceUpdate`, which makes Swarm replace the
  # task. It returns Swarm's verdict on that update, like a deploy (`await_update/2`).
  @impl true
  def restart(service_id) do
    with {:ok, existing} <- read_service(service_id),
         {:ok, spec} <- service_spec(existing) do
      force_update = get_in(spec, ["TaskTemplate", "ForceUpdate"]) || 0

      with :ok <-
             spec
             |> put_in(["TaskTemplate", "ForceUpdate"], force_update + 1)
             |> post_update(existing),
           {:ok, _id} <- await_update(existing["ID"], waiting(nil)) do
        :ok
      end
    end
  end

  @impl true
  def mounts(service_id) do
    case read_service(service_id) do
      {:ok, service} ->
        {:ok,
         service
         |> get_in(["Spec", "TaskTemplate", "ContainerSpec", "Mounts"])
         |> List.wrap()
         |> Enum.map(&parse_mount/1)}

      {:error, {:not_found, _}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_mount(%{"Target" => target} = mount) do
    %{
      type: mount["Type"] || "volume",
      source: mount["Source"],
      target: target,
      read_only: mount["ReadOnly"] == true
    }
  end

  # A task's volumes and folders are on the node that runs it, and this host can only read
  # its own. So a service is paused only when its tasks are known to be here.
  @impl true
  def pause_record(service_id) do
    with {:ok, service} <- read_service(service_id),
         {:ok, replicas} <- replicated(service),
         {:ok, tasks} <- list_tasks(%{"service" => [service["ID"]]}),
         :ok <- on_this_node(tasks) do
      {:ok, %{"id" => service["ID"], "replicas" => replicas}}
    else
      {:error, {:not_found, _}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp replicated(%{"Spec" => %{"Mode" => %{"Replicated" => %{"Replicas" => replicas}}}}),
    do: {:ok, replicas}

  defp replicated(%{"Spec" => %{"Mode" => mode}}),
    do: {:error, {:cannot_pause_service_mode, mode |> Map.keys() |> Enum.join(", ")}}

  defp on_this_node(tasks) do
    nodes =
      tasks
      |> Enum.filter(&(&1["DesiredState"] in @active_desired_states))
      |> Enum.map(& &1["NodeID"])
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()

    case Client.get("/info") do
      {:ok, %{"Swarm" => %{"NodeID" => here}}} when nodes == [here] -> :ok
      {:ok, %{"Swarm" => %{"NodeID" => _here, "Nodes" => 1}}} when nodes == [] -> :ok
      {:ok, %{"Swarm" => %{"NodeID" => _here}}} when nodes == [] -> {:error, :node_unknown}
      {:ok, %{"Swarm" => %{"NodeID" => here}}} -> {:error, {:on_another_node, nodes -- [here]}}
      {:ok, other} -> {:error, {:unexpected_info_body, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  # A service scaled to zero keeps its id, spec, networks and volumes.
  @impl true
  def pause(%{"replicas" => 0}), do: :ok

  def pause(%{"id" => id}) do
    with :ok <- scale(id, 0), :ok <- await_no_tasks(id) do
      :ok
    else
      {:error, reason} -> {:error, {:not_paused, id, reason}}
    end
  end

  @impl true
  def resume(%{"replicas" => 0}), do: :ok

  def resume(%{"id" => id, "replicas" => replicas}) do
    case scale(id, replicas) do
      {:error, {:not_found, _}} -> {:error, :not_found}
      result -> result
    end
  end

  defp scale(id, replicas) do
    with {:ok, service} <- read_service(id),
         {:ok, spec} <- service_spec(service) do
      spec
      |> Map.put("Mode", %{"Replicated" => %{"Replicas" => replicas}})
      |> post_update(service)
    end
  end

  # Swarm kills a container that outlives its own stop period, so every task ends. A task
  # it has stopped is `shutdown`, or gone from the list once its node reports it removed.
  defp await_no_tasks(id) do
    with {:ok, tasks} <- list_tasks(%{"service" => [id]}) do
      if Enum.all?(tasks, &(task_state(&1) in ["shutdown", "remove" | @ended_states])),
        do: :ok,
        else: await_no_tasks_again(id)
    end
  end

  defp await_no_tasks_again(id),
    do: after_interval(id, waiting(nil), fn _wait -> await_no_tasks(id) end)

  # A service's state is read off its tasks, so the services are listed with theirs: one
  # `/tasks` call for all of them, not one per service.
  @impl true
  def list_services do
    filters = Jason.encode!(%{"label" => ["homelab.managed=true"]})

    with {:ok, services} <- list_managed_services(filters),
         {:ok, tasks} <- tasks_of(services) do
      by_service = Enum.group_by(tasks, & &1["ServiceID"])
      Enum.reduce_while(services, {:ok, []}, &add_service_status(&1, &2, by_service))
    end
  end

  defp add_service_status(service, {:ok, acc}, by_service) do
    case parse_service_status(service, Map.get(by_service, service["ID"], [])) do
      {:ok, status} -> {:cont, {:ok, acc ++ [status]}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp list_managed_services(filters) do
    case Client.get("/services?filters=#{URI.encode(filters)}") do
      {:ok, services} when is_list(services) -> {:ok, services}
      {:ok, other} -> {:error, {:unexpected_services_body, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp tasks_of([]), do: {:ok, []}
  defp tasks_of(services), do: list_tasks(%{"service" => Enum.map(services, & &1["ID"])})

  # The service and every task Swarm keeps for it. The tasks are the only place Swarm
  # says what is running, so a lookup whose tasks cannot be read fails with the reason.
  @impl true
  def get_service(service_id) do
    case Client.get("/services/#{service_id}") do
      {:ok, %{"ID" => id} = service} when is_binary(id) ->
        with {:ok, tasks} <- list_tasks(%{"service" => [id]}) do
          parse_service_status(service, tasks)
        end

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, {:not_found, _}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def health_check(service_id) do
    tasks_filter = Jason.encode!(%{"service" => [service_id], "desired-state" => ["running"]})

    case Client.get("/tasks?filters=#{URI.encode(tasks_filter)}") do
      {:ok, tasks} when is_list(tasks) ->
        if Enum.all?(tasks, &task_healthy?/1) and tasks != [] do
          {:ok, :healthy}
        else
          {:ok, :unhealthy}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def stats(service_id) do
    with {:ok, container_id} <- get_running_container_id(service_id),
         {:ok, data} <- Client.get("/containers/#{container_id}/stats?stream=false") do
      {:ok, parse_stats(data)}
    end
  end

  defp get_running_container_id(service_id) do
    tasks_filter = Jason.encode!(%{"service" => [service_id], "desired-state" => ["running"]})

    case Client.get("/tasks?filters=#{URI.encode(tasks_filter)}") do
      {:ok, tasks} when is_list(tasks) ->
        running_task =
          Enum.find(tasks, fn t ->
            get_in(t, ["Status", "State"]) == "running"
          end)

        case running_task do
          nil ->
            {:error, :no_running_container}

          task ->
            container_id = get_in(task, ["Status", "ContainerStatus", "ContainerID"])
            if container_id, do: {:ok, container_id}, else: {:error, :no_container_id}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_stats(data) do
    cpu_percent = calc_cpu_percent(data)
    memory_usage = get_in(data, ["memory_stats", "usage"]) || 0
    memory_limit = get_in(data, ["memory_stats", "limit"]) || 0

    {network_rx, network_tx} =
      (data["networks"] || %{})
      |> Enum.reduce({0, 0}, fn {_iface, stats}, {rx_acc, tx_acc} ->
        rx = Map.get(stats, "rx_bytes", 0) + rx_acc
        tx = Map.get(stats, "tx_bytes", 0) + tx_acc
        {rx, tx}
      end)

    %{
      cpu_percent: cpu_percent,
      memory_usage: memory_usage,
      memory_limit: memory_limit,
      network_rx: network_rx,
      network_tx: network_tx
    }
  end

  defp calc_cpu_percent(%{"cpu_stats" => cpu_stats, "precpu_stats" => precpu_stats}) do
    cpu_usage = cpu_stats["cpu_usage"] || %{}
    precpu_usage = precpu_stats["cpu_usage"] || %{}
    total_delta = (cpu_usage["total"] || 0) - (precpu_usage["total"] || 0)
    system_delta = (cpu_stats["system_cpu_usage"] || 0) - (precpu_stats["system_cpu_usage"] || 0)
    num_cpus = cpu_stats["online_cpus"] || 1

    if system_delta > 0 and num_cpus > 0 do
      total_delta / system_delta * num_cpus * 100
    else
      0.0
    end
  end

  defp calc_cpu_percent(_), do: 0.0

  @impl true
  def logs(service_id, opts \\ []) do
    tail = Keyword.get(opts, :tail, 100)
    timestamps = if Keyword.get(opts, :timestamps, false), do: "true", else: "false"

    path =
      "/services/#{service_id}/logs?stdout=true&stderr=true&tail=#{tail}&timestamps=#{timestamps}"

    with {:ok, tty?} <- tty?(service_id),
         {:ok, body} <- Client.get(path) do
      LogStream.parse(body, tty?)
    end
  end

  # Swarm omits `TTY` from the spec when it is false.
  defp tty?(service_id) do
    case Client.get("/services/#{service_id}") do
      {:ok, %{"Spec" => %{"TaskTemplate" => %{"ContainerSpec" => spec}}}} ->
        {:ok, Map.get(spec, "TTY", false)}

      {:ok, body} ->
        {:error, {:unexpected_inspect_body, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def list_networks do
    case Client.get("/networks") do
      {:ok, networks} when is_list(networks) ->
        {:ok, Enum.map(networks, &parse_network/1)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def list_volumes do
    case Client.get("/volumes") do
      {:ok, %{"Volumes" => volumes}} when is_list(volumes) ->
        {:ok, Enum.map(volumes, &parse_volume/1)}

      {:ok, _} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_network(net) do
    %{
      name: net["Name"] || "",
      driver: net["Driver"] || "",
      labels: net["Labels"] || %{}
    }
  end

  defp parse_volume(vol) do
    %{
      name: vol["Name"] || "",
      driver: vol["Driver"] || "",
      labels: vol["Labels"] || %{}
    }
  end

  # --- Payload Builders ---

  defp build_service_create_payload(spec) do
    networks = build_networks(spec)

    %{
      "Name" => spec.service_name,
      "Labels" => spec.labels,
      "UpdateConfig" => build_update_config(),
      "RollbackConfig" => build_rollback_config(),
      "TaskTemplate" => %{
        "ContainerSpec" => build_container_spec(spec),
        "Resources" => build_resources(spec),
        "Networks" => networks,
        "RestartPolicy" => build_restart_policy(spec)
      },
      "Mode" => %{
        "Replicated" => %{
          "Replicas" => spec.replicas
        }
      },
      "EndpointSpec" => build_endpoint_spec(spec.ports)
    }
    |> maybe_add_mounts(spec)
    |> maybe_put_log_driver(Map.get(spec, :log_config))
  end

  # See `Homelab.Docker.LogConfig`. nil = the daemon's default.
  defp maybe_put_log_driver(payload, nil), do: payload

  defp maybe_put_log_driver(payload, %{driver: driver, options: options}),
    do: put_in(payload, ["TaskTemplate", "LogDriver"], %{"Name" => driver, "Options" => options})

  # Swarm CANNOT pass a device. `--device` / `DeviceRequests` are rejected in swarm mode,
  # and the device-support proposal (moby/swarmkit#2682) has been open since 2018 with no
  # road map. A GPU is reachable only as a GENERIC RESOURCE the node advertises in its
  # daemon.json -- and reserving it is *scheduling only*. It picks a node with a free GPU;
  # it does not put a device in the container. The actual injection is done by the vendor
  # runtime hook (nvidia-container-runtime / amd-container-runtime), which must be the
  # node's default-runtime, reading the visible-devices env var SpecBuilder set.
  #
  # If the Kind does not match the node's advertisement byte-for-byte, Swarm does not
  # error -- the task sits pending forever. GpuFacts.preflight_swarm/1 refuses the deploy
  # before that can happen.
  defp build_resources(spec) do
    limits = %{
      "MemoryBytes" => spec.memory_limit,
      "NanoCPUs" => spec.cpu_limit
    }

    case Map.get(spec, :gpu) do
      nil ->
        %{"Limits" => limits}

      %{kind: kind, count: count} ->
        %{
          "Limits" => limits,
          "Reservations" => %{
            "GenericResources" => [
              %{"DiscreteResourceSpec" => %{"Kind" => kind, "Value" => count}}
            ]
          }
        }
    end
  end

  defp build_container_spec(spec) do
    base = %{
      "Image" => spec.image,
      "Env" => env_to_list(spec.env),
      # The identity labels go on the TASK CONTAINER too, not only on the service.
      #
      # They were service-only, and every consumer of them reads CONTAINERS:
      # `list_services/0` here and in the Engine filter on `homelab.managed=true`, and the
      # reconciler's orphan sweep reads `homelab.tenant`/`homelab.app` off a container. So
      # a Swarm-era workload was invisible to all of it. Two consequences, opposite in
      # sign: the reconciler saw no container for a deployment that was running perfectly
      # well and failed it with "Container not found" — and the orphan sweep could not see
      # those containers either, which is the only reason it never tried to reap them.
      #
      # It also leaves nothing to match on afterwards. Switching the orchestrator to Engine
      # strands the deployment: its `external_id` is a service id, and no running container
      # carries a label that says which deployment it belongs to.
      #
      # `homelab.*` ONLY — deliberately not `spec.labels` wholesale. Traefik rejects a
      # workload carrying both this provider's network label and the other's ("both Docker
      # and Swarm labels are defined") and silently skips it, so copying the traefik.*
      # labels onto the task container risks un-routing every Swarm workload. Routing stays
      # a service-level concern; identity does not.
      "Labels" => identity_labels(spec.labels)
    }

    base
    |> maybe_put_user(Map.get(spec, :user))
    |> maybe_put_healthcheck(Map.get(spec, :health_check))
    |> put_entrypoint_and_command(Map.get(spec, :entrypoint), Map.get(spec, :command))
    # Capabilities and sysctls ARE expressible here, unlike devices — but under
    # different names than the Engine's (`CapabilityAdd`, not `CapAdd`), and only from
    # API 1.41. ReqClient speaks the version the daemon reports, so they take effect on
    # a daemon at 1.41 or later.
    |> maybe_put_list("CapabilityAdd", Map.get(spec, :capabilities_add))
    |> maybe_put_list("CapabilityDrop", Map.get(spec, :capabilities_drop))
    |> maybe_put_sysctls(Map.get(spec, :sysctls))
  end

  # Who this container belongs to, and nothing about how it is reached.
  defp identity_labels(labels) when is_map(labels) do
    labels
    |> Enum.filter(fn {key, _value} -> String.starts_with?(to_string(key), "homelab.") end)
    |> Map.new()
  end

  defp identity_labels(_labels), do: %{}

  defp maybe_put_sysctls(spec, sysctls) when is_map(sysctls) and map_size(sysctls) > 0,
    do: Map.put(spec, "Sysctls", sysctls)

  defp maybe_put_sysctls(spec, _sysctls), do: spec

  # Swarm's names are INVERTED relative to the Engine's: ContainerSpec.Command is the
  # ENTRYPOINT, and ContainerSpec.Args is the command. Swapping them silently runs the
  # entrypoint as an argument to itself.
  #
  # An empty Command is the same as none: the executor reads it only when it is
  # non-empty (moby daemon/cluster/executor/container/container.go), and the image's
  # entrypoint runs. So a cleared entrypoint is said by making the command the
  # entrypoint, which the executor runs with an empty Cmd: the same process the Engine
  # runs for `Entrypoint: [], Cmd: command`. A cleared entrypoint with no command is
  # refused before this, by `preflight_entrypoint/1`.
  defp put_entrypoint_and_command(container, [], [_ | _] = command),
    do: Map.put(container, "Command", command)

  defp put_entrypoint_and_command(container, entrypoint, command) do
    container
    |> maybe_put_list("Command", entrypoint)
    |> maybe_put_list("Args", command)
  end

  # [] is dropped: Swarm treats an empty list in these fields exactly as an absent one.
  defp maybe_put_list(spec, _key, nil), do: spec
  defp maybe_put_list(spec, _key, []), do: spec
  defp maybe_put_list(spec, key, value) when is_list(value), do: Map.put(spec, key, value)
  defp maybe_put_list(spec, _key, _value), do: spec

  # Preserve an adopted container's uid:gid; omitted for greenfield deploys.
  defp maybe_put_user(spec, user) when is_binary(user) and user != "",
    do: Map.put(spec, "User", user)

  defp maybe_put_user(spec, _user), do: spec

  defp maybe_put_healthcheck(spec, healthcheck) when is_map(healthcheck),
    do: Map.put(spec, "Healthcheck", healthcheck)

  defp maybe_put_healthcheck(spec, _healthcheck), do: spec

  # A host-network service attaches to exactly one thing: `host`. Swarm accepts the
  # predefined host network as a task's network (it is how `--network host` reaches a
  # service), but a task in the host namespace has no endpoint on any overlay, so
  # naming a second network alongside it is rejected. No aliases either — the host
  # network has no embedded DNS to register one in.
  defp build_networks(%{host_network: true}), do: [%{"Target" => "host"}]

  defp build_networks(spec) do
    # Aliases go on the PRIMARY network only: that is where the rest of an adopted stack
    # lives, and it is the name its siblings resolve.
    primary = [
      case Map.get(spec, :network_aliases, []) do
        [] -> %{"Target" => spec.network}
        aliases -> %{"Target" => spec.network, "Aliases" => aliases}
      end
    ]

    bridges = Enum.map(Map.get(spec, :bridge_networks, []), &%{"Target" => &1})

    # `routing_networks` is the spec's own statement of which networks Traefik must be
    # able to reach this workload on: the route network of a routed one, and nothing for a
    # workload whose access is "Internal only". The driver does not infer it from a label.
    routing = Enum.map(Map.get(spec, :routing_networks, []), &%{"Target" => &1})

    primary ++ bridges ++ routing
  end

  defp build_endpoint_spec(ports) when is_list(ports) and length(ports) > 0 do
    port_configs =
      Enum.map(ports, fn p ->
        %{
          # Specs built before UDP support carry no :protocol key at all; those are TCP.
          "Protocol" => Map.get(p, :protocol) || "tcp",
          "TargetPort" => String.to_integer(to_string(p.internal)),
          "PublishedPort" => String.to_integer(to_string(p.external)),
          "PublishMode" => "ingress"
        }
      end)

    %{"Mode" => "vip", "Ports" => port_configs}
  end

  defp build_endpoint_spec(_), do: %{"Mode" => "vip"}

  defp build_service_update_payload(spec) do
    build_service_create_payload(spec)
  end

  # How Swarm swaps tasks when a service is updated: stop the old task, start the new
  # one, and if the new one fails, put the previous spec back. The old and new task
  # mount the same data, so they never run at the same time.
  #
  # `rollback` is safe only because every update this driver posts waits for Swarm's
  # verdict (`await_update/2`) and fails on `rollback_completed`: a converge, a restart,
  # a publish and an unpublish. Without that wait, the previous version would come back
  # healthy and the caller would take it for the change it asked for.
  #
  # Monitor is left at Swarm's default (5s); see `await_update/2` for what it counts.
  defp build_update_config do
    %{"Order" => "stop-first", "Parallelism" => 1, "FailureAction" => "rollback"}
  end

  # The rollback stops the failed task before starting the previous one, for the same
  # reason. Swarm never rolls a rollback back: a rollback that fails pauses.
  defp build_rollback_config do
    %{"Order" => "stop-first", "Parallelism" => 1, "FailureAction" => "pause"}
  end

  defp maybe_add_mounts(payload, spec) do
    case spec.volumes do
      [] ->
        payload

      volumes ->
        mounts =
          Enum.map(volumes, fn vol ->
            %{
              "Source" => vol.source,
              "Target" => vol.target,
              "Type" => vol[:type] || "bind",
              # Was hardcoded false, so a read-only mount was silently widened to
              # writable for every Swarm service.
              "ReadOnly" => Map.get(vol, :read_only, false)
            }
          end)

        put_in(payload, ["TaskTemplate", "ContainerSpec", "Mounts"], mounts)
    end
  end

  defp env_to_list(env) when is_map(env) do
    Enum.map(env, fn {key, value} -> "#{key}=#{value}" end)
  end

  # --- Response Parsers ---

  defp parse_service_status(service, tasks) do
    spec = service["Spec"] || %{}
    container_spec = get_in(spec, ["TaskTemplate", "ContainerSpec"]) || %{}
    replicas = replicas(spec)

    running = running_tasks(tasks)

    with {:ok, {state, health}} <- observed(service, replicas, tasks),
         {:ok, started_at} <- run_started_at(running) do
      {:ok,
       %{
         id: service["ID"],
         name: spec["Name"],
         state: state,
         health: health,
         replicas: replicas,
         image: unpinned(container_spec["Image"] || ""),
         labels: spec["Labels"] || %{},
         started_at: started_at,
         # Swarm starts a task once: a container that exits is replaced by a new task.
         runs: Enum.map(running, & &1["ID"])
       }}
    end
  end

  defp running_tasks(tasks) do
    Enum.filter(
      tasks,
      &(&1["DesiredState"] in @active_desired_states and task_state(&1) == "running")
    )
  end

  # When the latest of the running tasks started: the time of its last status change,
  # which the agent writes only when the status changes (swarmkit agent/exec/controller.go,
  # `Do`), so for a running task the moment it began running. None when no task runs, or
  # when a running task carries no time.
  defp run_started_at([]), do: {:ok, nil}

  defp run_started_at(running) do
    stamps = Enum.map(running, &get_in(&1, ["Status", "Timestamp"]))

    if Enum.all?(stamps, &is_binary/1),
      do: latest_time(stamps),
      else: {:ok, nil}
  end

  defp latest_time(stamps) do
    Enum.reduce_while(stamps, {:ok, nil}, fn stamp, {:ok, latest} ->
      case parse_time(stamp) do
        {:ok, time} -> {:cont, {:ok, later(latest, time)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp later(nil, time), do: time
  defp later(latest, time), do: Enum.max([latest, time], DateTime)

  defp replicas(%{"Mode" => %{"Replicated" => %{"Replicas" => n}}}), do: n
  defp replicas(_spec), do: 1

  # What the service's tasks show, as `{state, health}`. Swarm reports health in one
  # place, the state of a service's tasks: it holds a task in `starting` until the
  # container's own healthcheck passes and only then moves it to `running`, so a running
  # task IS the healthcheck result.
  #
  # Only the tasks Swarm still means to run say what is up. Swarm keeps the tasks that
  # ended too, and when it means to run none (a restart policy that gave up, a task it
  # has not created yet), the newest task says why:
  #
  #   * a task Swarm means to run is `running`: `:running`, `:healthy`.
  #   * one is still coming up (`pending` through `starting`, or a restart waiting out
  #     its delay, whose desired state is `ready`): `:pending`, `:starting`.
  #   * none, and the newest task ended on its own as a failure: `:failed`.
  #   * none, and the newest task completed or was shut down: `:stopped`.
  #   * no task at all: `:stopped` for a service scaled to zero, otherwise `:pending`:
  #     Swarm has not created its tasks yet.
  #
  # While Swarm is updating the service, it is `:pending` whatever its tasks show.
  defp observed(service, replicas, tasks) do
    active = Enum.filter(tasks, &(&1["DesiredState"] in @active_desired_states))
    states = Enum.map(active, &task_state/1)

    status =
      cond do
        "running" in states -> {:ok, {:running, :healthy}}
        Enum.any?(states, &(&1 in @starting_states)) -> {:ok, {:pending, :starting}}
        tasks == [] and replicas == 0 -> {:ok, {:stopped, :none}}
        tasks == [] -> {:ok, {:pending, :none}}
        true -> newest_ended(tasks)
      end

    case {status, service["UpdateStatus"]} do
      {{:ok, {_state, health}}, %{"State" => "updating"}} -> {:ok, {:pending, health}}
      _ -> status
    end
  end

  defp newest_ended(tasks) do
    with {:ok, dated} <- dated(tasks) do
      {_created_at, newest} = Enum.max_by(dated, &elem(&1, 0), DateTime)

      if task_state(newest) in @failed_states,
        do: {:ok, {:failed, :unhealthy}},
        else: {:ok, {:stopped, :none}}
    end
  end

  defp dated(tasks) do
    Enum.reduce_while(tasks, {:ok, []}, fn task, {:ok, acc} ->
      case parse_time(task["CreatedAt"]) do
        {:ok, created_at} -> {:cont, {:ok, [{created_at, task} | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp task_state(%{"Status" => %{"State" => state}}) when is_binary(state), do: state
  defp task_state(_), do: nil

  defp task_healthy?(%{"Status" => %{"State" => "running"}}), do: true
  defp task_healthy?(_), do: false
end
