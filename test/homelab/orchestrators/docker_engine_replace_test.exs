defmodule Homelab.Orchestrators.DockerEngineReplaceTest do
  @moduledoc """
  Redeploying over a running container on Docker Engine: the previous container is kept,
  stopped, until its replacement is proven, and comes back if the replacement fails.

  The Docker client is backed by a small in-memory daemon (an Agent holding containers
  by id), so each test asserts what is left on the host afterwards rather than which
  calls were made. The daemon also records any moment at which two containers of the
  same deployment were running at once, which must never happen: they share data.
  """

  use ExUnit.Case, async: false

  import Mox

  @moduletag :capture_log

  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Repo

  setup :verify_on_exit!

  # The replace records the restart policy of the container it sets aside.
  setup tags do
    Homelab.DataCase.setup_sandbox(tags)
  end

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    # A replacement still not healthy at this deadline has failed.
    Application.put_env(:homelab, :await_health_timeout_ms, 200)

    on_exit(fn ->
      Application.delete_env(:homelab, :await_health_interval_ms)
      Application.delete_env(:homelab, :await_health_timeout_ms)
    end)

    {:ok, daemon} =
      Agent.start_link(fn ->
        %{
          containers: %{},
          next: 1,
          plans: [],
          overlap: [],
          network_inspect: {:ok, %{"Driver" => "bridge"}}
        }
      end)

    stub_daemon(daemon)
    %{daemon: daemon}
  end

  @deployment_id "42"
  @labels %{"homelab.managed" => "true", "homelab.deployment_id" => @deployment_id}
  @on_failure %{"Name" => "on-failure", "MaximumRetryCount" => 3}

  defp spec(overrides \\ %{}) do
    Map.merge(
      %{
        service_name: "myapp",
        image: "nginx:latest",
        network: "myapp_net",
        env: %{},
        labels: @labels,
        memory_limit: 0,
        cpu_limit: 0,
        volumes: [],
        ports: []
      },
      overrides
    )
  end

  describe "a replacement that fails" do
    test "to start leaves the previous container running under its name", %{daemon: daemon} do
      old = add_container(daemon, "myapp", "running")

      plan_next(daemon, %{start: {:error, {:http_error, 500, %{"message" => "port in use"}}}})

      assert {:error, {:http_error, 500, %{"message" => "port in use"}}} =
               DockerEngine.deploy(spec())

      assert [%{id: ^old, name: "myapp", state: "running", restart_policy: @on_failure}] =
               containers(daemon)

      assert overlap(daemon) == []
    end

    test "to become healthy leaves the previous container running under its name", %{
      daemon: daemon
    } do
      old = add_container(daemon, "myapp", "running")

      plan_next(daemon, %{health: ["starting", "starting", "unhealthy"], output: "curl: (7)"})

      assert {:error, {:replacement_not_proven, new_id, {:unhealthy, "curl: (7)"}}} =
               DockerEngine.deploy(spec())

      assert new_id != old

      assert [%{id: ^old, name: "myapp", state: "running", restart_policy: @on_failure}] =
               containers(daemon)

      assert overlap(daemon) == []
    end

    test "by exiting before it is healthy leaves the previous container running", %{
      daemon: daemon
    } do
      old = add_container(daemon, "myapp", "running")
      plan_next(daemon, %{health: ["starting"], exits_after: 2})

      assert {:error, {:replacement_not_proven, _new, {:exited, "exited", 1}}} =
               DockerEngine.deploy(spec())

      assert [%{id: ^old, name: "myapp", state: "running"}] = containers(daemon)
    end

    test "with no healthcheck, by not running once started, leaves the previous one running",
         %{daemon: daemon} do
      old = add_container(daemon, "myapp", "running")
      plan_next(daemon, %{exits_after: 0})

      assert {:error, {:replacement_not_proven, _new, {:exited, "exited", 1}}} =
               DockerEngine.deploy(spec())

      assert [%{id: ^old, name: "myapp", state: "running"}] = containers(daemon)
    end

    test "to be created leaves the previous container running under its name", %{
      daemon: daemon
    } do
      old = add_container(daemon, "myapp", "running")
      plan_next(daemon, %{create: {:error, {:http_error, 500, %{"message" => "no space"}}}})

      assert {:error, {:http_error, 500, %{"message" => "no space"}}} =
               DockerEngine.deploy(spec())

      assert [%{id: ^old, name: "myapp", state: "running", restart_policy: @on_failure}] =
               containers(daemon)
    end

    test "reports both reasons when the previous container cannot be started again", %{
      daemon: daemon
    } do
      old = add_container(daemon, "myapp", "running", start: {:error, :daemon_gone})
      plan_next(daemon, %{health: ["unhealthy"]})

      assert {:error,
              {:previous_not_restored, ^old, :daemon_gone,
               {:replacement_not_proven, _new, {:unhealthy, nil}}}} =
               DockerEngine.deploy(spec())

      assert [%{id: ^old, name: "myapp", state: "exited"}] = containers(daemon)
    end

    test "never starts the previous container while the new one could not be removed", %{
      daemon: daemon
    } do
      old = add_container(daemon, "myapp", "running")
      plan_next(daemon, %{health: ["unhealthy"], delete: {:error, :busy}})

      assert {:error,
              {:previous_not_restored, ^old, {:new_container_not_removed, new, :busy},
               {:replacement_not_proven, new, {:unhealthy, nil}}}} =
               DockerEngine.deploy(spec())

      assert %{state: "exited"} = Enum.find(containers(daemon), &(&1.id == old))
      assert overlap(daemon) == []
    end
  end

  describe "a replacement that is proven" do
    test "removes the previous container only once the new one is healthy", %{daemon: daemon} do
      old = add_container(daemon, "myapp", "running")
      plan_next(daemon, %{health: ["starting", "starting", "healthy"]})

      assert {:ok, new} = DockerEngine.deploy(spec())

      assert [%{id: ^new, name: "myapp", state: "running"}] = containers(daemon)
      assert overlap(daemon) == []

      # The previous container was still there, stopped and renamed out of the way, at
      # every inspect of the new one before it was healthy.
      assert Agent.get(daemon, & &1.previous_seen_while_proving) == [
               {"myapp-previous", "exited", %{"Name" => "no"}},
               {"myapp-previous", "exited", %{"Name" => "no"}}
             ]

      refute Enum.any?(containers(daemon), &(&1.id == old))
    end

    test "with no healthcheck, removes the previous container once the new one runs", %{
      daemon: daemon
    } do
      add_container(daemon, "myapp", "running")

      assert {:ok, new} = DockerEngine.deploy(spec())
      assert [%{id: ^new, name: "myapp", state: "running"}] = containers(daemon)
    end

    test "a first deploy creates and starts with nothing to replace", %{daemon: daemon} do
      assert {:ok, new} = DockerEngine.deploy(spec())
      assert [%{id: ^new, name: "myapp", state: "running"}] = containers(daemon)
    end
  end

  describe "a replace that never finished" do
    test "is put back before the deploy, so the previous container is not left behind", %{
      daemon: daemon
    } do
      previous = add_set_aside(daemon, @on_failure)

      add_container(daemon, "myapp", "running")
      plan_next(daemon, %{health: ["healthy"]})

      assert {:ok, new} = DockerEngine.deploy(spec())

      assert [%{id: ^new, name: "myapp", state: "running"}] = containers(daemon)
      refute Enum.any?(containers(daemon), &(&1.id == previous))
      assert overlap(daemon) == []
    end

    test "gives the previous container its name back when the replace then fails", %{
      daemon: daemon
    } do
      previous = add_set_aside(daemon, @on_failure)
      plan_next(daemon, %{health: ["unhealthy"]})

      assert {:error, {:replacement_not_proven, _new, _why}} = DockerEngine.deploy(spec())

      assert [%{id: ^previous, name: "myapp", state: "running", restart_policy: @on_failure}] =
               containers(daemon)
    end

    test "leaves the previous container running when the deploy then fails before it replaces",
         %{daemon: daemon} do
      previous = add_set_aside(daemon, @on_failure)
      fail_network_inspect(daemon)

      assert {:error, {:http_error, 500, _}} = DockerEngine.deploy(spec())

      assert [%{id: ^previous, name: "myapp", state: "running", restart_policy: @on_failure}] =
               containers(daemon)

      assert Repo.all(Homelab.Docker.SetAsideContainer) == []
    end

    test "puts back stopped a previous container that was stopped when it was set aside", %{
      daemon: daemon
    } do
      previous = add_set_aside(daemon, @on_failure, false)
      fail_network_inspect(daemon)

      assert {:error, {:http_error, 500, _}} = DockerEngine.deploy(spec())

      assert [%{id: ^previous, name: "myapp", state: "exited", restart_policy: @on_failure}] =
               containers(daemon)
    end

    test "fails naming a stopped previous container whose running state was not recorded", %{
      daemon: daemon
    } do
      previous = add_set_aside(daemon, @on_failure, nil)

      assert {:error,
              {:interrupted_replace_not_recovered, "myapp",
               {:running_state_not_recorded, ^previous}}} = DockerEngine.deploy(spec())

      assert [%{id: ^previous, name: "myapp", state: "exited"}] = containers(daemon)
      assert [%{container_id: ^previous}] = Repo.all(Homelab.Docker.SetAsideContainer)
    end

    test "leaves a container of that name alone when it belongs to another deployment", %{
      daemon: daemon
    } do
      other =
        add_container(daemon, "myapp-previous", "running",
          labels: %{"homelab.managed" => "true", "homelab.deployment_id" => "7"}
        )

      assert {:ok, new} = DockerEngine.deploy(spec())

      assert containers(daemon) |> Enum.map(&{&1.id, &1.name}) |> Enum.sort() ==
               Enum.sort([{other, "myapp-previous"}, {new, "myapp"}])
    end
  end

  # --- the in-memory daemon --------------------------------------------------

  # What a replace the app stopped part way leaves: the previous container stopped under
  # `myapp-previous` with its restart policy off, and the policy it had and that it was
  # running recorded.
  defp add_set_aside(daemon, restart_policy, running \\ true) do
    id = add_container(daemon, "myapp-previous", "exited", restart_policy: %{"Name" => "no"})

    Repo.insert!(%Homelab.Docker.SetAsideContainer{
      container_id: id,
      name: "myapp",
      restart_policy: restart_policy,
      running: running
    })

    id
  end

  defp add_container(daemon, name, state, opts \\ []) do
    Agent.get_and_update(daemon, fn s ->
      id = "c#{s.next}"

      container = %{
        id: id,
        name: name,
        state: state,
        labels: Keyword.get(opts, :labels, @labels),
        restart_policy: Keyword.get(opts, :restart_policy, @on_failure),
        plan: %{start: Keyword.get(opts, :start, :ok)},
        inspects: 0
      }

      {id, %{s | containers: Map.put(s.containers, id, container), next: s.next + 1}}
    end)
  end

  # Every network inspect fails, so a deploy fails at its network, after the recovery of an
  # interrupted replace and before the create.
  defp fail_network_inspect(daemon) do
    error = {:error, {:http_error, 500, %{"message" => "network inspect failed"}}}
    Agent.update(daemon, &%{&1 | network_inspect: error})
  end

  # How the next container created behaves.
  defp plan_next(daemon, plan), do: Agent.update(daemon, &%{&1 | plans: &1.plans ++ [plan]})

  defp containers(daemon) do
    daemon
    |> Agent.get(& &1.containers)
    |> Map.values()
    |> Enum.map(&Map.take(&1, [:id, :name, :state, :restart_policy]))
  end

  defp overlap(daemon), do: Agent.get(daemon, & &1.overlap)

  defp stub_daemon(daemon) do
    stub(Homelab.Mocks.DockerClient, :post_stream, fn "/images/create" <> _, _opts -> :ok end)

    stub(Homelab.Mocks.DockerClient, :get, fn path, _opts ->
      case path do
        "/info" -> {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}
        "/networks/" <> _ -> Agent.get(daemon, & &1.network_inspect)
        "/containers/" <> rest -> inspect_container(daemon, String.trim_trailing(rest, "/json"))
      end
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      case String.split(path, ["/", "?"], trim: true) do
        ["containers", "create", "name=" <> name] -> create(daemon, name, body)
        ["containers", ref, "stop"] -> set_state(daemon, ref, "exited")
        ["containers", ref, "start"] -> start(daemon, ref)
        ["containers", ref, "rename", "name=" <> name] -> rename(daemon, ref, name)
        ["containers", ref, "update"] -> update(daemon, ref, body)
      end
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn "/containers/" <> rest, _opts ->
      [ref | _] = String.split(rest, "?")
      delete(daemon, ref)
    end)
  end

  defp find(s, ref) do
    Enum.find(Map.values(s.containers), &(&1.id == ref or &1.name == ref))
  end

  defp not_found, do: {:error, {:not_found, %{"message" => "No such container"}}}

  defp inspect_container(daemon, ref) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil ->
          {not_found(), s}

        c ->
          c = advance(c)
          s = put_in(s.containers[c.id], %{c | inspects: c.inspects + 1})
          s = note_previous_while_proving(s, c)
          {{:ok, inspect_body(c)}, s}
      end
    end)
  end

  # A planned container exits once it has been inspected `exits_after` times.
  defp advance(%{plan: %{exits_after: n}, state: "running", inspects: i} = c) when i >= n,
    do: %{c | state: "exited"}

  defp advance(c), do: c

  defp note_previous_while_proving(s, %{plan: %{health: _}, state: "running"} = c) do
    previous = Enum.find(Map.values(s.containers), &(&1.name == "myapp-previous"))

    seen =
      if previous && health_status(c) != "healthy",
        do: [{previous.name, previous.state, previous.restart_policy}],
        else: []

    Map.update(s, :previous_seen_while_proving, seen, &(&1 ++ seen))
  end

  defp note_previous_while_proving(s, _c), do: s

  defp health_status(%{plan: %{health: statuses}, inspects: i}),
    do: Enum.at(statuses, i, List.last(statuses))

  defp inspect_body(c) do
    state =
      %{
        "Status" => c.state,
        "Running" => c.state == "running",
        "ExitCode" => if(c.state == "exited", do: 1, else: 0)
      }
      |> put_health(c)

    %{
      "Id" => c.id,
      "Name" => "/" <> c.name,
      "State" => state,
      "HostConfig" => %{"RestartPolicy" => c.restart_policy},
      "Config" => %{"Labels" => c.labels}
    }
  end

  defp put_health(state, %{plan: %{health: _} = plan} = c) do
    log = if plan[:output], do: [%{"Output" => plan.output <> "\n"}], else: []
    Map.put(state, "Health", %{"Status" => health_status(c), "Log" => log})
  end

  defp put_health(state, _c), do: state

  defp create(daemon, name, body) do
    Agent.get_and_update(daemon, fn s ->
      # A create refused for its name never reaches the plan.
      {plan, plans} =
        case {find(s, name), s.plans} do
          {nil, [plan | rest]} -> {plan, rest}
          {_, plans} -> {%{}, plans}
        end

      s = %{s | plans: plans}

      cond do
        find(s, name) ->
          {{:error, {:conflict, %{"message" => "name in use"}}}, s}

        match?({:error, _}, plan[:create]) ->
          {plan.create, s}

        true ->
          id = "c#{s.next}"

          container = %{
            id: id,
            name: name,
            state: "created",
            labels: body["Labels"],
            restart_policy: body["HostConfig"]["RestartPolicy"],
            plan: Map.put_new(plan, :start, :ok),
            inspects: 0
          }

          {{:ok, %{"Id" => id}},
           %{s | containers: Map.put(s.containers, id, container), next: s.next + 1}}
      end
    end)
  end

  defp start(daemon, ref) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil ->
          {not_found(), s}

        %{state: "running"} ->
          {{:ok, :not_modified}, s}

        %{plan: %{start: {:error, _} = error}} ->
          {error, s}

        c ->
          s = record_overlap(s, c)
          {{:ok, %{}}, put_in(s.containers[c.id], %{c | state: "running", inspects: 0})}
      end
    end)
  end

  defp record_overlap(s, c) do
    running =
      s.containers
      |> Map.values()
      |> Enum.filter(
        &(&1.id != c.id and &1.state == "running" and
            &1.labels["homelab.deployment_id"] == c.labels["homelab.deployment_id"])
      )

    if running == [],
      do: s,
      else: %{s | overlap: s.overlap ++ [{c.id, Enum.map(running, & &1.id)}]}
  end

  defp set_state(daemon, ref, state) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil -> {not_found(), s}
        c -> {{:ok, %{}}, put_in(s.containers[c.id], %{c | state: state})}
      end
    end)
  end

  defp rename(daemon, ref, name) do
    Agent.get_and_update(daemon, fn s ->
      cond do
        find(s, name) -> {{:error, {:conflict, %{"message" => "name in use"}}}, s}
        c = find(s, ref) -> {{:ok, %{}}, put_in(s.containers[c.id], %{c | name: name})}
        true -> {not_found(), s}
      end
    end)
  end

  defp update(daemon, ref, %{"RestartPolicy" => policy}) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil -> {not_found(), s}
        c -> {{:ok, %{}}, put_in(s.containers[c.id], %{c | restart_policy: policy})}
      end
    end)
  end

  defp delete(daemon, ref) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil ->
          {not_found(), s}

        %{plan: %{delete: {:error, _} = error}} ->
          {error, s}

        c ->
          {{:ok, %{}}, %{s | containers: Map.delete(s.containers, c.id)}}
      end
    end)
  end
end
