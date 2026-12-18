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
    3. Prove it: see `await_proven/1`.
    4. Only then remove the previous container.

  If anything from step 1 on fails, the new container is removed and the previous one
  renamed back, given its restart policy again and started; the replace fails with the
  reason. If bringing the previous one back fails too, both reasons are returned.

  The restart policy is turned off because a stopped container is not always left
  stopped: the daemon restarts `always` containers, and `on-failure` ones that exited
  non-zero, when it restarts itself. That would run the previous container next to the
  new one, on the same data.

  Docker keeps a container's id across stop, rename and start, so an id held for the
  previous container keeps naming it throughout.

  A container is owned by `{label, value}`: the label it carries that says which
  deployment or system service it is. Containers carrying another value are never
  removed or renamed here.
  """

  alias Homelab.Docker.Client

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
  the new container under `name`; `start` starts it, given its id.
  """
  @spec replace(String.t(), create_fun(), start_fun()) :: {:ok, String.t()} | {:error, term()}
  def replace(name, create, start) do
    case read_previous(name) do
      {:ok, previous} ->
        result =
          with :ok <- set_aside(previous, name) do
            bring_up_replacement(create, start, previous)
          end

        case result do
          {:ok, new_id} ->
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
      {:ok, %{"Id" => id} = container} when is_binary(id) ->
        {:ok, %{id: id, restart_policy: get_in(container, ["HostConfig", "RestartPolicy"])}}

      {:ok, other} ->
        {:error, {:unexpected_inspect_body, other}}

      {:error, reason} ->
        {:error, reason}
    end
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

  defp bring_up_replacement(create, start, previous) do
    case create.() do
      {:ok, new_id} ->
        with {:ok, _} <- start.(new_id),
             :ok <- await_proven(new_id),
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
  either): when Docker reports it `healthy`. It has failed when Docker reports it
  `unhealthy`, or when the container has exited or died. No timer of ours is needed:
  Docker reports `unhealthy` after `retries` consecutive failed checks once the start
  period is over, so the healthcheck's own start period, interval, timeout and retries
  bound the wait. The Dockerfile reference gives their defaults as 0s, 30s, 30s and 3.

  Without one: when it is running, the same thing `DockerEngine.health_check/1` and the
  release's AwaitHealth step count as ready.
  """
  @spec await_proven(String.t()) :: :ok | {:error, term()}
  def await_proven(id) do
    case Client.get("/containers/#{id}/json") do
      {:ok, %{"State" => state}} when is_map(state) ->
        case proven(state) do
          :proven ->
            :ok

          :waiting ->
            Process.sleep(proof_interval_ms())
            await_proven(id)

          {:failed, why} ->
            {:error, {:replacement_not_proven, id, why}}
        end

      {:ok, other} ->
        {:error, {:replacement_not_proven, id, {:unexpected_inspect_body, other}}}

      {:error, reason} ->
        {:error, {:replacement_not_proven, id, reason}}
    end
  end

  defp proven(%{"Status" => status} = state) when status in ["exited", "dead"],
    do: {:failed, {:exited, status, state["ExitCode"]}}

  defp proven(%{"Health" => %{"Status" => "healthy"}}), do: :proven

  defp proven(%{"Health" => %{"Status" => "unhealthy"} = health}),
    do: {:failed, {:unhealthy, last_health_output(health)}}

  defp proven(%{"Health" => %{"Status" => _starting}}), do: :waiting

  defp proven(%{"Running" => true}), do: :proven

  defp proven(state), do: {:failed, {:not_running, state["Status"]}}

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
  defp reinstate_after_failed_replace(previous, name, new_id, reason) do
    result =
      with :ok <- remove_new(new_id),
           :ok <- ensure_named(previous.id, name),
           :ok <- put_restart_policy(previous.id, previous.restart_policy || %{"Name" => "no"}),
           {:ok, _} <- Client.post("/containers/#{previous.id}/start") do
        :ok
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
  """
  @spec recover_interrupted(String.t(), owner()) :: :ok | {:error, term()}
  def recover_interrupted(name, owner) do
    case Client.get("/containers/#{previous_name(name)}/json") do
      {:error, {:not_found, _}} ->
        :ok

      {:ok, %{"Id" => previous_id} = previous} ->
        if owned_by?(previous, owner),
          do: put_previous_back(name, previous_id, owner),
          else: :ok

      {:ok, other} ->
        {:error, {:interrupted_replace_not_recovered, name, {:unexpected_inspect_body, other}}}

      {:error, reason} ->
        {:error, {:interrupted_replace_not_recovered, name, reason}}
    end
  end

  defp put_previous_back(name, previous_id, owner) do
    with :ok <- remove_unproven(name, owner),
         :ok <- ensure_named(previous_id, name) do
      :ok
    else
      {:error, reason} -> {:error, {:interrupted_replace_not_recovered, name, reason}}
    end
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
