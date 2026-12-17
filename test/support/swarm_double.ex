defmodule Homelab.SwarmDouble do
  @moduledoc """
  A Docker Swarm manager, as far as `Homelab.Orchestrators.DockerSwarm` asks one, served
  through `Homelab.Mocks.DockerClient` and backed by an Agent.

  Until an update is posted, the service and its tasks are what `start/1` was given.
  After, every read of the service takes the next frame of the script, and the last
  frame repeats. A frame says what `UpdateStatus` is, which tasks exist, and which of
  them run the service's current spec (what `_up-to-date` answers). Once an update is
  posted the service carries a `PreviousSpec`, as Swarm's does; a frame can override
  any field of the service (`frame/4`), `"PreviousSpec" => nil` for one Swarm rolled
  back.

  Options:

    * `:service`: the service as inspected before any update. Needs `"ID"`.
    * `:tasks`: its tasks before any update. Default `[]`.
    * `:frames`: the script after an update is posted. Default: one frame that reports
      the update completed, with the tasks unchanged and all of them on the current
      spec.
    * `:networks`: network name => ID, for `/networks/<name>`. Others are not found.
      `:any` answers every name with an overlay network.
    * `:containers`: container ID => its inspect body.
    * `:on_read`: called before each read of the service by ID, so a test can look at
      the app while the driver waits.
  """

  import ExUnit.Assertions
  import Mox

  @doc "Starts the double and stubs the Docker client mock with it."
  def start(opts) do
    service = Keyword.fetch!(opts, :service)
    tasks = Keyword.get(opts, :tasks, [])

    frames = Keyword.get_lazy(opts, :frames, fn -> [completed(tasks)] end)

    {:ok, swarm} =
      Agent.start_link(fn ->
        %{service: service, tasks: tasks, posted: [], paths: [], frames: frames, frame: nil}
      end)

    networks = Keyword.get(opts, :networks, %{})
    containers = Keyword.get(opts, :containers, %{})
    on_read = Keyword.get(opts, :on_read, fn -> :ok end)
    id = service["ID"]

    stub(Homelab.Mocks.DockerClient, :post_stream, pull())

    stub(Homelab.Mocks.DockerClient, :post, fn
      "/services/create", _body, _opts ->
        {:error, {:conflict, %{"message" => "name conflicts with an existing object"}}}

      "/services/" <> rest = path, body, _opts ->
        assert rest =~ "/update?version="
        Agent.update(swarm, &%{&1 | posted: &1.posted ++ [body], paths: &1.paths ++ [path]})
        {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/info", _opts ->
        {:ok, %{"Swarm" => %{"LocalNodeState" => "active", "ControlAvailable" => true}}}

      "/networks/" <> name, _opts ->
        name = URI.decode(name)

        cond do
          networks == :any ->
            {:ok, %{"Id" => "id-of-#{name}", "Driver" => "overlay"}}

          Map.has_key?(networks, name) ->
            {:ok, %{"Id" => networks[name], "Driver" => "overlay"}}

          true ->
            {:error, {:not_found, %{"message" => "network #{name} not found"}}}
        end

      "/containers/" <> rest, _opts ->
        container = rest |> String.replace_suffix("/json", "")

        case Map.fetch(containers, container) do
          {:ok, body} -> {:ok, body}
          :error -> {:error, {:not_found, %{"message" => "No such container"}}}
        end

      "/services?" <> _, _opts ->
        with {:ok, current} <- read_service(swarm), do: {:ok, [current]}

      "/services/" <> _, _opts ->
        on_read.()
        read_service(swarm)

      "/tasks?filters=" <> filters, _opts ->
        filters = filters |> URI.decode() |> Jason.decode!()
        assert filters["service"] == [id]
        read_tasks(swarm, filters)
    end)

    swarm
  end

  @digest "sha256:9a4f0e8f5d6b0d2c6f0c1b5e7a3d2c1b0a9f8e7d6c5b4a39281706f5e4d3c2b1"

  @doc "The digest `pull/0` reports, unless given another."
  def digest, do: @digest

  @doc """
  A `post_stream` stub for an image pull that succeeds and reports `digest`, as the
  daemon's progress stream does ("Digest: sha256:…"). A caller that passes no
  `:on_event` reads none of the stream, as with the real client.
  """
  def pull(digest \\ @digest) do
    fn "/images/create?" <> _, opts ->
      case opts[:on_event] do
        nil -> :ok
        on_event -> on_event.(%{"status" => "Digest: " <> digest})
      end

      :ok
    end
  end

  @doc """
  A frame of the script: `UpdateStatus`, the tasks, the IDs `_up-to-date` names, and
  fields of the service that differ from what `start/1` was given.
  """
  def frame(status, tasks, current, service \\ %{}),
    do: %{status: status, tasks: tasks, current: current, service: service}

  # The default script: Swarm completed the update, and the tasks `start/1` was given run
  # the current spec. The update started after the newest of them was created.
  defp completed(tasks) do
    started_at =
      tasks
      |> Enum.map(& &1["CreatedAt"])
      |> Enum.max(fn -> "2026-01-01T00:00:00Z" end)

    frame(
      %{"State" => "completed", "Message" => "update completed", "StartedAt" => started_at},
      tasks,
      Enum.map(tasks, & &1["ID"])
    )
  end

  @doc "The bodies of the updates posted, in order."
  def posted(swarm), do: Agent.get(swarm, & &1.posted)

  @doc "The paths the updates were posted to, query included, in order."
  def posted_paths(swarm), do: Agent.get(swarm, & &1.paths)

  @doc "The frames not read yet."
  def frames_left(swarm), do: Agent.get(swarm, & &1.frames)

  @doc "A task as `/tasks` returns it."
  def task(id, state, desired, created_at, opts \\ []) do
    status =
      %{
        "State" => state,
        "Err" => Keyword.get(opts, :err),
        "Message" => Keyword.get(opts, :message)
      }
      |> maybe_container(Keyword.get(opts, :container))

    %{
      "ID" => id,
      "ServiceID" => Keyword.get(opts, :service, "svc1"),
      "Slot" => 1,
      "CreatedAt" => created_at,
      "DesiredState" => desired,
      "Status" => status
    }
  end

  defp maybe_container(status, nil), do: status

  defp maybe_container(status, container),
    do: Map.put(status, "ContainerStatus", %{"ContainerID" => container, "ExitCode" => 0})

  defp read_service(swarm) do
    Agent.get_and_update(swarm, fn
      %{posted: []} = state ->
        {{:ok, state.service}, state}

      %{frames: [frame | rest]} = state ->
        {{:ok, after_update(state.service, frame)}, %{state | frames: rest, frame: frame}}

      %{frames: [], frame: frame} = state ->
        {{:ok, after_update(state.service, frame)}, state}
    end)
  end

  # Posting an update keeps the spec it replaced as `PreviousSpec` (swarmkit
  # manager/controlapi/service.go, UpdateService).
  defp after_update(service, frame) do
    service
    |> Map.put("PreviousSpec", service["Spec"] || %{})
    |> Map.put("UpdateStatus", frame.status)
    |> Map.merge(frame.service)
  end

  defp read_tasks(swarm, filters) do
    {tasks, current} =
      Agent.get(swarm, fn
        %{frame: nil, tasks: tasks} -> {tasks, Enum.map(tasks, & &1["ID"])}
        %{frame: frame} -> {frame.tasks, frame.current}
      end)

    tasks =
      if Map.has_key?(filters, "_up-to-date"),
        do: Enum.filter(tasks, &(&1["ID"] in current)),
        else: tasks

    {:ok, filter_tasks(tasks, filters)}
  end

  @doc "Applies the `desired-state` filter of a `/tasks` query, as the daemon does."
  def filter_tasks(tasks, %{"desired-state" => states}),
    do: Enum.filter(tasks, &(&1["DesiredState"] in states))

  def filter_tasks(tasks, _filters), do: tasks
end
