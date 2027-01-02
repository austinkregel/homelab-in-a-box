defmodule Homelab.Docker.ContainerReplace do
  @moduledoc """
  Replaces a container that holds a name with a new one, keeping the previous container
  until the new one is proven, and never running the two at the same time.

  Used for deployments (`Homelab.Orchestrators.DockerEngine`) and for the system
  containers (`Homelab.Infrastructure`, `Homelab.Infrastructure.Registry`): both mount the
  same data as their predecessor, and Traefik binds the same host ports.

    1. Stop the previous container, set its restart policy to "no" and rename it to
       `previous_name/1`, so the new one can take the name.
    2. Create the new container and start it (the caller's `create` and `start`).
    3. Prove it: see `await_proven/2`.
    4. Only then remove the previous container.

  If anything from step 1 on fails, the new container is removed and the previous one
  renamed back, given its restart policy again and started; the replace fails with the
  reason. If bringing the previous one back fails too, both reasons are returned.

  The restart policy is turned off because a stopped container is not always left
  stopped: the daemon restarts `always` containers, and `on-failure` ones that exited
  non-zero, when it restarts itself. That would run the previous container next to the
  new one, on the same data.

  The policy it had, and whether it was running, are recorded in the database
  (`Homelab.Docker.SetAsideContainer`) before step 1, and the record is deleted once the
  previous container is removed or brought back. A replace the app never finished is put
  right from that record by `recover_interrupted/2`: by then the daemon only says `no`
  and stopped.

  Docker keeps a container's id across stop, rename and start, so an id held for the
  previous container keeps naming it throughout.

  A container is owned by `{label, value}`: the label it carries that says which
  deployment or system service it is. Containers carrying another value are never
  removed or renamed here.
  """

  import Ecto.Query, only: [from: 2]

  alias Homelab.Deployments.ReleaseSteps.AwaitHealth
  alias Homelab.Docker.{Client, SetAsideContainer}
  alias Homelab.Repo

  @type owner :: {String.t(), String.t()}
  @type create_fun :: (-> {:ok, String.t()} | {:error, term()})
  @type start_fun :: (String.t() -> {:ok, term()} | {:error, term()})

  @doc """
  Creates the container under `name` and starts it, replacing the container that holds
  the name if there is one.

  A replace that never finished is put right first (`recover_interrupted/2`). A new
  container that is created and does not start is removed again, so it does not hold the
  name. Returns `{:ok, id}` of the running container.
  """
  @spec put(String.t(), owner(), create_fun(), start_fun()) ::
          {:ok, String.t()} | {:error, term()}
  def put(name, owner, create, start) do
    with :ok <- recover_interrupted(name, owner) do
      case create.() do
        {:ok, id} -> start_created(id, start)
        {:error, {:conflict, _}} -> replace(name, create, start)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Creates a container named `name` from the Engine API `body`. A 2xx answer with no `Id`
  is an error of this call, not a crash.
  """
  @spec create_named(String.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def create_named(name, body) do
    case Client.post("/containers/create?name=#{name}", body) do
      {:ok, %{"Id" => id}} -> {:ok, id}
      {:ok, other} -> {:error, {:unexpected_create_body, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Starts a container just created under a free name, and removes it again if it does not
  start: nothing else would ever clear it, and the next replace would take it for the
  container to replace.
  """
  @spec start_created(String.t(), start_fun()) :: {:ok, String.t()} | {:error, term()}
  def start_created(id, start) do
    case start.(id) do
      {:ok, _} -> {:ok, id}
      {:error, reason} -> remove_unproven_new(id, reason)
    end
  end

  @doc """
  Replaces the container holding `name`, as the moduledoc describes. `create` must create
  the new container under `name`; `start` starts it, given its id. `opts` are
  `await_proven/2`'s.
  """
  @spec replace(String.t(), create_fun(), start_fun(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def replace(name, create, start, opts \\ []) do
    case read_previous(name) do
      {:ok, previous} ->
        previous = record_set_aside(previous, name)

        result =
          with :ok <- set_aside(previous, name) do
            bring_up_replacement(create, start, previous, opts)
          end

        case result do
          {:ok, new_id} ->
            forget_set_aside(previous.id)
            {:ok, new_id}

          {:error, reason} ->
            {:error, reinstate_after_failed_replace(previous, name, nil, reason)}

          {:error, reason, new_id} ->
            {:error, reinstate_after_failed_replace(previous, name, new_id, reason)}
        end

      {:error, reason} ->
        {:error, {:previous_container_unreadable, name, reason}}
    end
  end

  defp read_previous(name) do
    case Client.get("/containers/#{name}/json") do
      {:ok,
       %{
         "Id" => id,
         "HostConfig" => %{"RestartPolicy" => %{} = policy},
         "State" => %{"Running" => running}
       }}
      when is_binary(id) and is_boolean(running) ->
        {:ok, %{id: id, restart_policy: policy, running: running}}

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Persisted before the container is touched, so a replace the app never finishes
  # leaves the policy and running state for `recover_interrupted/2` to give back. A row
  # already there for this container is from a replace of it that never finished, after
  # the container may already have been stopped and its policy turned off, so that row's
  # values are the ones kept.
  defp record_set_aside(previous, name) do
    Repo.insert!(
      %SetAsideContainer{
        container_id: previous.id,
        name: name,
        restart_policy: previous.restart_policy,
        running: previous.running
      },
      on_conflict: :nothing,
      conflict_target: :container_id
    )

    record = Repo.get!(SetAsideContainer, previous.id)
    %{previous | restart_policy: record.restart_policy, running: record.running}
  end

  defp forget_set_aside(id) do
    Repo.delete_all(from s in SetAsideContainer, where: s.container_id == ^id)
    :ok
  end

  # Stop before turning the policy off: the daemon rejects `/update` on a container
  # that is restarting, and a stopped container is one it will not restart on its own.
  #
  # A failure here is undone like any later one. A stop that errored may still have
  # stopped the container, and starting one that is running is a no-op (304).
  defp set_aside(previous, name) do
    with {:ok, _} <- Client.post("/containers/#{previous.id}/stop"),
         :ok <- put_restart_policy(previous.id, %{"Name" => "no"}),
         {:ok, _} <- Client.post("/containers/#{previous.id}/rename?name=#{previous_name(name)}") do
      :ok
    else
      {:error, reason} -> {:error, {:set_aside_failed, previous.id, reason}}
    end
  end

  defp bring_up_replacement(create, start, previous, opts) do
    case create.() do
      {:ok, new_id} ->
        with {:ok, _} <- start.(new_id),
             :ok <- await_proven(new_id, opts),
             :ok <- remove_previous(previous) do
          {:ok, new_id}
        else
          {:error, reason} -> {:error, reason, new_id}
        end

      {:error, reason} ->
        {:error, reason, nil}
    end
  end

  defp remove_previous(previous) do
    case Client.delete("/containers/#{previous.id}?force=true") do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:previous_container_not_removed, previous.id, reason}}
    end
  end

  @doc "The name a previous container is kept under while its replacement is proven."
  @spec previous_name(String.t()) :: String.t()
  def previous_name(name), do: "#{name}-previous"

  @doc """
  Waits until a new container is proven.

  With a healthcheck (the image's or the spec's; Docker reports `State.Health` for
  either): when Docker reports it `healthy`. An `unhealthy` report is not the end of it:
  a container can report unhealthy before it first reports healthy (a VPN client while
  its tunnel comes up), so the wait goes on until it is healthy or the deadline passes.
  The deadline is the one a first deploy waits for its container to be ready
  (`AwaitHealth.timeout_ms/0`), so a first deploy and a replace give a container the
  same time, unless `opts[:timeout_ms]` gives another. At the deadline the replace has
  failed, with the last health report.

  It has failed at once when the container has exited or died, or when the daemon has
  restarted it more than `opts[:restarts_allowed]` times: under a restart policy that never
  gives up, one that crashes at every start would otherwise use up the whole deadline while
  the previous version is down. Without the option there is no such limit.

  Without a healthcheck: when it has been running for `AwaitHealth.stable_ms/0` since it
  started, with no restart, the rule the release's AwaitHealth step applies on a first
  deploy (`AwaitHealth.up?/3`). One seen running the moment it was started may be about
  to exit. It has failed at once when it restarts: the daemon restarting it by its
  restart policy, which counts the restart in `RestartCount` (0 from the start this
  replace gave it), or it starting again under a new `StartedAt`.
  """
  @spec await_proven(String.t(), keyword()) :: :ok | {:error, term()}
  def await_proven(id, opts \\ []) do
    timeout_ms = opts[:timeout_ms] || AwaitHealth.timeout_ms()
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_proven(id, deadline, opts[:restarts_allowed], nil)
  end

  # `started` is the `StartedAt` the container was first seen running with, nil until then.
  defp await_proven(id, deadline, allowed, started) do
    case Client.get("/containers/#{id}/json") do
      {:ok, %{"State" => state} = container} when is_map(state) ->
        case proven(state, container["RestartCount"], allowed, started) do
          :proven ->
            :ok

          {:waiting, last, started} ->
            wait_again(id, deadline, allowed, last, started)

          {:failed, why} ->
            {:error, {:replacement_not_proven, id, why}}
        end

      {:ok, other} ->
        {:error, {:replacement_not_proven, id, {:unexpected_inspect_body, other}}}

      {:error, reason} ->
        {:error, {:replacement_not_proven, id, reason}}
    end
  end

  # Past the deadline the replace has failed with `last`, what the last look found: the
  # last health report, or how long it had been running.
  defp wait_again(id, deadline, allowed, last, started) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, {:replacement_not_proven, id, last}}
    else
      Process.sleep(proof_interval_ms())
      await_proven(id, deadline, allowed, started)
    end
  end

  defp proven(%{"Status" => status} = state, _restarts, _allowed, _started)
       when status in ["exited", "dead"],
       do: {:failed, {:exited, status, state["ExitCode"]}}

  defp proven(%{"Health" => %{"Status" => "healthy"}}, _restarts, _allowed, _started),
    do: :proven

  defp proven(%{"Health" => %{}}, restarts, allowed, _started)
       when is_integer(restarts) and is_integer(allowed) and restarts > allowed,
       do: {:failed, {:restarted, restarts}}

  defp proven(%{"Health" => %{"Status" => "unhealthy"} = health}, _restarts, _allowed, started),
    do: {:waiting, {:unhealthy, last_health_output(health)}, started}

  defp proven(%{"Health" => %{"Status" => starting}}, _restarts, _allowed, started),
    do: {:waiting, {:health, starting}, started}

  defp proven(%{"Restarting" => true}, restarts, _allowed, _started),
    do: {:failed, {:restarted, restarts}}

  defp proven(%{"Running" => true}, restarts, _allowed, _started)
       when is_integer(restarts) and restarts > 0,
       do: {:failed, {:restarted, restarts}}

  defp proven(%{"Running" => true} = state, restarts, _allowed, started) do
    started_at = state["StartedAt"]

    if started != nil and started_at != started do
      {:failed, {:restarted, restarts}}
    else
      case ran_long_enough(started_at) do
        {:ok, true} -> :proven
        {:ok, false} -> {:waiting, {:running_since, started_at}, started_at}
        {:error, reason} -> {:failed, reason}
      end
    end
  end

  defp proven(state, _restarts, _allowed, _started),
    do: {:failed, {:not_running, state["Status"]}}

  defp ran_long_enough(started_at) do
    cond do
      AwaitHealth.stable_ms() == 0 ->
        {:ok, true}

      is_binary(started_at) ->
        case DateTime.from_iso8601(started_at) do
          {:ok, time, _offset} -> {:ok, AwaitHealth.ran_long_enough?(time, DateTime.utc_now())}
          {:error, _} -> {:error, {:start_time_unreadable, started_at}}
        end

      true ->
        {:error, {:start_time_unreadable, started_at}}
    end
  end

  # What the last check printed: the reason the operator needs to see.
  defp last_health_output(%{"Log" => [_ | _] = log}) do
    case List.last(log) do
      %{"Output" => output} when is_binary(output) -> String.trim(output)
      _ -> nil
    end
  end

  defp last_health_output(_health), do: nil

  # The interval the release's AwaitHealth step polls at.
  defp proof_interval_ms, do: Application.get_env(:homelab, :await_health_interval_ms, 3_000)

  # Removes the new container, then gives the previous one back its name and restart
  # policy and starts it. Returns the failure to report: `reason` when the previous
  # container is running again, or both reasons when it could not be brought back.
  #
  # The previous container is never started while the new one may still exist: they
  # share data.
  #
  # The record of the previous container is kept when it could not be brought back: it is
  # still set aside, or part way back, and `recover_interrupted/2` gives it its policy.
  defp reinstate_after_failed_replace(previous, name, new_id, reason) do
    result =
      with :ok <- remove_new(new_id),
           :ok <- ensure_named(previous.id, name),
           :ok <- put_restart_policy(previous.id, previous.restart_policy),
           {:ok, _} <- Client.post("/containers/#{previous.id}/start") do
        forget_set_aside(previous.id)
      end

    case result do
      :ok -> reason
      {:error, restore_reason} -> {:previous_not_restored, previous.id, restore_reason, reason}
    end
  end

  @doc """
  Removes a new container that was not proven, and returns `reason`, the failure that
  made it so; or both reasons when it could not be removed.
  """
  @spec remove_unproven_new(String.t(), term()) :: {:error, term()}
  def remove_unproven_new(new_id, reason) do
    case remove_new(new_id) do
      :ok -> {:error, reason}
      {:error, remove_reason} -> {:error, {:unproven_not_removed, remove_reason, reason}}
    end
  end

  @doc "Removes a new container. Nil (none was created) and one already gone count as removed."
  @spec remove_new(String.t() | nil) :: :ok | {:error, term()}
  def remove_new(nil), do: :ok

  def remove_new(new_id) do
    case Client.delete("/containers/#{new_id}?force=true") do
      {:ok, _} -> :ok
      {:error, {:not_found, _}} -> :ok
      {:error, reason} -> {:error, {:new_container_not_removed, new_id, reason}}
    end
  end

  @doc """
  Renames container `id` to `name` unless it is already called that. Read from the daemon
  rather than assumed: the failure being undone may have come before or after the
  rename, and a step re-run after a crash may find it done already.
  """
  @spec ensure_named(String.t(), String.t()) :: :ok | {:error, term()}
  def ensure_named(id, name) do
    case Client.get("/containers/#{id}/json") do
      {:ok, %{"Name" => current}} when current in [name, "/" <> name] ->
        :ok

      {:ok, %{"Name" => _}} ->
        case Client.post("/containers/#{id}/rename?name=#{name}") do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:rename_failed, id, reason}}
        end

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Sets container `id`'s restart policy."
  @spec put_restart_policy(String.t(), map()) :: :ok | {:error, term()}
  def put_restart_policy(id, policy) do
    case Client.post("/containers/#{id}/update", %{"RestartPolicy" => policy}) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:restart_policy_not_set, id, reason}}
    end
  end

  @doc """
  Puts right a replace that never finished, because the app stopped part way. That
  leaves the previous container under `previous_name/1`, stopped. The name is then free,
  so the next create would succeed with no replace at all, and the previous container
  would stay behind for good.

  So it is put back first: whatever holds the name was never proven and is removed, and
  the previous container gets its name back. The caller then replaces it as usual. A
  container under that name that `owner` does not own is left alone.

  Every container a replace of `name` set aside and that holds the name again, put back
  here or stopped before it was ever renamed, gets back the restart policy recorded for
  it when it was set aside, and is started again if it was running then. Left at `no`, a
  container the replace then brings back would stay down after the daemon or the host
  restarts; left stopped, it would stay down whenever the replace that follows does not
  go ahead. A container under `previous_name/1` with no recorded policy is not put back:
  its policy before the replace is not known. A record from before the running state was
  kept does not say whether to start it: if the container is stopped, the recovery fails
  with `{:running_state_not_recorded, id}` until it is started by hand. A failed start is
  returned.
  """
  @spec recover_interrupted(String.t(), owner()) :: :ok | {:error, term()}
  def recover_interrupted(name, owner) do
    with :ok <- put_previous_back(name, owner),
         :ok <- restore_recorded(name) do
      :ok
    else
      {:error, reason} -> {:error, {:interrupted_replace_not_recovered, name, reason}}
    end
  end

  defp put_previous_back(name, owner) do
    case Client.get("/containers/#{previous_name(name)}/json") do
      {:error, {:not_found, _}} ->
        :ok

      {:ok, %{"Id" => previous_id} = previous} ->
        if owned_by?(previous, owner),
          do: rename_back(previous_id, name, owner),
          else: :ok

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rename_back(previous_id, name, owner) do
    with :ok <- recorded?(previous_id),
         :ok <- remove_unproven(name, owner) do
      ensure_named(previous_id, name)
    end
  end

  defp recorded?(id) do
    if Repo.get(SetAsideContainer, id),
      do: :ok,
      else: {:error, {:restart_policy_not_recorded, id}}
  end

  defp restore_recorded(name) do
    from(s in SetAsideContainer, where: s.name == ^name)
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn record, :ok ->
      case restore_set_aside(record, name) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A recorded container that is gone has nothing to give back. One still under another
  # name is still set aside, and keeps its record and its `no` policy: the daemon must
  # not start it beside whatever holds the name.
  #
  # One that holds the name again is started if it was running when it was set aside.
  # The replace that follows sets it aside again if it goes ahead; if it does not (its
  # create fails, or the deploy fails before it), the previous version is left running
  # rather than down. The record is kept until it is started, so a failed start is
  # retried by the next recovery.
  defp restore_set_aside(%SetAsideContainer{container_id: id} = record, name) do
    case Client.get("/containers/#{id}/json") do
      {:error, {:not_found, _}} ->
        forget_set_aside(id)

      {:ok, %{"Name" => current} = container} when current in [name, "/" <> name] ->
        with :ok <- put_restart_policy(id, record.restart_policy),
             :ok <- restore_running(record, container) do
          forget_set_aside(id)
        end

      {:ok, %{"Name" => _}} ->
        :ok

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp restore_running(%SetAsideContainer{running: true, container_id: id}, _container) do
    case Client.post("/containers/#{id}/start") do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:previous_not_started, id, reason}}
    end
  end

  defp restore_running(%SetAsideContainer{running: false}, _container), do: :ok

  # A record written before the running state was kept. A container running now needs
  # nothing; one that is stopped may or may not have been running before, so recovery
  # fails until it is started by hand.
  defp restore_running(%SetAsideContainer{running: nil, container_id: id}, container) do
    if get_in(container, ["State", "Running"]) == true,
      do: :ok,
      else: {:error, {:running_state_not_recorded, id}}
  end

  @doc """
  Removes the container holding `name`, which `owner` owns and which was never proven. A
  free name is already the state wanted; a container `owner` does not own is an error.
  """
  @spec remove_unproven(String.t(), owner()) :: :ok | {:error, term()}
  def remove_unproven(name, owner) do
    case Client.get("/containers/#{name}/json") do
      {:error, {:not_found, _}} ->
        :ok

      {:ok, %{"Id" => id} = container} ->
        if owned_by?(container, owner) do
          remove_new(id)
        else
          {:error, {:name_held_by_another_container, name, id}}
        end

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Whether the inspected `container` carries `owner`'s label and value."
  @spec owned_by?(map(), owner()) :: boolean()
  def owned_by?(container, {label, value}),
    do: get_in(container, ["Config", "Labels", label]) == value
end
