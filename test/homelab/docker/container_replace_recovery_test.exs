defmodule Homelab.Docker.ContainerReplaceRecoveryTest do
  @moduledoc """
  A replace the app never finished, because it stopped part way, is put right with the
  restart policy the previous container had before it was set aside.

  Setting a container aside turns its restart policy off. One brought back with the
  policy still `no` runs until the host or the daemon restarts, and then stays down.

  The crash is the real one: the replace runs against a small in-memory daemon (an Agent
  holding containers by id) and the process exits at the step named, so whatever the
  replace recorded before that step is what the recovery has to work from.
  """

  use Homelab.DataCase, async: false

  import Mox

  alias Homelab.Docker.{Client, ContainerReplace}
  alias Homelab.Orchestrators.DockerEngine

  @moduletag :capture_log

  setup :verify_on_exit!

  @name "app"
  @owner {"homelab.deployment_id", "42"}
  @labels %{"homelab.deployment_id" => "42"}
  @always %{"Name" => "always", "MaximumRetryCount" => 0}

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    Application.put_env(:homelab, :await_health_interval_ms, 1)
    on_exit(fn -> Application.delete_env(:homelab, :await_health_interval_ms) end)

    {:ok, daemon} = Agent.start_link(fn -> %{containers: %{}, next: 1, crash_on: nil} end)
    stub_daemon(daemon)
    %{daemon: daemon}
  end

  describe "a replace interrupted once the previous container was renamed aside" do
    setup %{daemon: daemon} do
      old = add_container(daemon, @name, "running", @always)
      crash_replace(daemon, :create)
      %{old: old}
    end

    test "is put back with the restart policy the container had", %{daemon: daemon, old: old} do
      assert %{name: "app-previous", state: "exited", restart_policy: %{"Name" => "no"}} =
               container(daemon, old)

      assert :ok = ContainerReplace.recover_interrupted(@name, @owner)

      assert %{name: @name, restart_policy: @always} = container(daemon, old)
    end

    test "and then replaced by one that fails is running again with that policy", %{
      daemon: daemon,
      old: old
    } do
      assert {:error, {:replacement_not_proven, _new, {:exited, "exited", 1}}} =
               ContainerReplace.put(@name, @owner, create(daemon, :exits), &start/1)

      assert [%{id: ^old, name: @name, state: "running", restart_policy: @always}] =
               containers(daemon)
    end
  end

  test "a replace interrupted after the policy was turned off and before the rename is " <>
         "put back with the policy the container had",
       %{daemon: daemon} do
    old = add_container(daemon, @name, "running", @always)
    crash_replace(daemon, :rename)

    assert %{name: @name, state: "exited", restart_policy: %{"Name" => "no"}} =
             container(daemon, old)

    assert :ok = ContainerReplace.recover_interrupted(@name, @owner)

    assert %{name: @name, restart_policy: @always} = container(daemon, old)
  end

  test "a failed replace gives the previous container back the policy it had", %{
    daemon: daemon
  } do
    old = add_container(daemon, @name, "running", @always)

    assert {:error, {:replacement_not_proven, _new, _why}} =
             ContainerReplace.put(@name, @owner, create(daemon, :exits), &start/1)

    assert [%{id: ^old, name: @name, state: "running", restart_policy: @always}] =
             containers(daemon)
  end

  # Set aside by a replace that recorded nothing about it: its policy before it was set
  # aside is not known, so it is not put back as though it were.
  test "a set-aside container with no recorded policy is an error, and is left as it is",
       %{daemon: daemon} do
    stray = add_container(daemon, "app-previous", "exited", %{"Name" => "no"})

    assert {:error,
            {:interrupted_replace_not_recovered, @name, {:restart_policy_not_recorded, ^stray}}} =
             ContainerReplace.recover_interrupted(@name, @owner)

    assert [%{id: ^stray, name: "app-previous", state: "exited"}] = containers(daemon)
  end

  # A container the daemon reports no restart policy for (a real daemon always reports
  # one) cannot be set aside: there would be no policy to give it back.
  test "a container replaced with no restart policy reported is not set aside", %{
    daemon: daemon
  } do
    old = add_container(daemon, @name, "running", nil)

    assert {:error, {:previous_container_unreadable, @name, {:unexpected_inspect_body, _}}} =
             ContainerReplace.put(@name, @owner, create(daemon, :runs), &start/1)

    assert [%{id: ^old, name: @name, state: "running"}] = containers(daemon)
  end

  describe "DockerEngine setting a stack member aside" do
    test "reads no record for a container with no restart policy reported", %{daemon: daemon} do
      old = add_container(daemon, @name, "running", nil)

      assert {:error, {:unexpected_inspect_body, _}} = DockerEngine.set_aside_record(old)
    end

    test "does not bring back a container whose record has no restart policy", %{
      daemon: daemon
    } do
      old = add_container(daemon, "app-previous", "exited", %{"Name" => "no"})
      record = %{"id" => old, "name" => @name, "deployment_label" => "42", "running" => true}

      assert {:error, {:not_reinstated, ^old, :restart_policy_not_recorded}} =
               DockerEngine.reinstate(record)

      assert [%{id: ^old, name: "app-previous", state: "exited"}] = containers(daemon)
    end
  end

  # --- the replace that crashes ------------------------------------------------

  # Runs a replace of `@name` that exits at `step`, the way the app stops when it
  # crashes or restarts there: nothing after it runs, nothing is undone.
  defp crash_replace(daemon, step) do
    Agent.update(daemon, &%{&1 | crash_on: step})

    assert {:replace_interrupted, ^step} =
             catch_exit(ContainerReplace.put(@name, @owner, create(daemon, :runs), &start/1))

    Agent.update(daemon, &%{&1 | crash_on: nil})
  end

  # --- the daemon --------------------------------------------------------------

  defp add_container(daemon, name, state, restart_policy) do
    Agent.get_and_update(daemon, fn s ->
      id = "c#{s.next}"

      c = %{
        id: id,
        seq: s.next,
        name: name,
        state: state,
        restart_policy: restart_policy,
        exits: false
      }

      {id, %{s | containers: Map.put(s.containers, id, c), next: s.next + 1}}
    end)
  end

  # The caller's create: a container under `@name` that either runs once started or
  # exits straight away. A crash planned at `:create` happens at the create that would
  # succeed, the one after the previous container was renamed aside.
  defp create(daemon, behaviour) do
    fn ->
      if Agent.get(daemon, &(&1.crash_on == :create and find(&1, @name) == nil)),
        do: exit({:replace_interrupted, :create})

      Agent.get_and_update(daemon, &create_in(&1, behaviour))
    end
  end

  defp create_in(s, behaviour) do
    if find(s, @name) do
      {{:error, {:conflict, %{"message" => "name in use"}}}, s}
    else
      id = "c#{s.next}"

      c = %{
        id: id,
        seq: s.next,
        name: @name,
        state: "created",
        restart_policy: @always,
        exits: behaviour == :exits
      }

      {{:ok, id}, %{s | containers: Map.put(s.containers, id, c), next: s.next + 1}}
    end
  end

  defp start(id) do
    case Client.post("/containers/#{id}/start") do
      {:ok, _} -> {:ok, id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp containers(daemon) do
    daemon
    |> Agent.get(& &1.containers)
    |> Map.values()
    |> Enum.sort_by(& &1.seq)
    |> Enum.map(&Map.take(&1, [:id, :name, :state, :restart_policy]))
  end

  defp container(daemon, id), do: Enum.find(containers(daemon), &(&1.id == id))

  defp stub_daemon(daemon) do
    stub(Homelab.Mocks.DockerClient, :get, fn "/containers/" <> rest, _opts ->
      inspect_container(daemon, String.replace_suffix(rest, "/json", ""))
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      post(daemon, String.split(path, ["/", "?"], trim: true), body)
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn "/containers/" <> rest, _opts ->
      [ref | _] = String.split(rest, "?")
      Agent.get_and_update(daemon, &remove_in(&1, ref))
    end)
  end

  defp remove_in(s, ref) do
    case find(s, ref) do
      nil -> {not_found(), s}
      c -> {{:ok, %{}}, %{s | containers: Map.delete(s.containers, c.id)}}
    end
  end

  defp not_found, do: {:error, {:not_found, %{"message" => "No such container"}}}

  defp find(s, ref), do: Enum.find(Map.values(s.containers), &(&1.id == ref or &1.name == ref))

  defp inspect_container(daemon, ref) do
    case Agent.get(daemon, &find(&1, ref)) do
      nil ->
        not_found()

      c ->
        {:ok,
         %{
           "Id" => c.id,
           "Name" => "/" <> c.name,
           "State" => %{
             "Status" => c.state,
             "Running" => c.state == "running",
             "ExitCode" => if(c.state == "exited", do: 1, else: 0)
           },
           "HostConfig" =>
             if(c.restart_policy, do: %{"RestartPolicy" => c.restart_policy}, else: %{}),
           "Config" => %{"Labels" => @labels}
         }}
    end
  end

  defp post(daemon, ["containers", ref, "start"], _body),
    do: Agent.get_and_update(daemon, &start_in(&1, ref))

  defp post(daemon, ["containers", ref, "stop"], _body),
    do: Agent.get_and_update(daemon, &put_field(&1, ref, :state, "exited"))

  defp post(daemon, ["containers", ref, "rename", "name=" <> name], _body) do
    if Agent.get(daemon, & &1.crash_on) == :rename, do: exit({:replace_interrupted, :rename})

    Agent.get_and_update(daemon, &rename_in(&1, ref, name))
  end

  defp post(daemon, ["containers", ref, "update"], %{"RestartPolicy" => policy}),
    do: Agent.get_and_update(daemon, &put_field(&1, ref, :restart_policy, policy))

  defp start_in(s, ref) do
    case find(s, ref) do
      nil -> {not_found(), s}
      %{state: "running"} -> {{:ok, :not_modified}, s}
      %{exits: true} -> put_field(s, ref, :state, "exited")
      _c -> put_field(s, ref, :state, "running")
    end
  end

  defp rename_in(s, ref, name) do
    if find(s, name),
      do: {{:error, {:conflict, %{"message" => "name in use"}}}, s},
      else: put_field(s, ref, :name, name)
  end

  defp put_field(s, ref, field, value) do
    case find(s, ref) do
      nil -> {not_found(), s}
      c -> {{:ok, %{}}, put_in(s.containers[c.id][field], value)}
    end
  end
end
