defmodule Homelab.Infrastructure.SystemContainerReplaceTest do
  @moduledoc """
  Replacing a running system container (Traefik, the registry, its pull-through mirror, a
  stale Pi-hole): the image is pulled first, and the running container keeps running, and
  keeps its name, until its replacement is running. A failed pull or a replacement that
  does not come up leaves the previous container running.

  The Docker client is backed by a small in-memory daemon (an Agent holding containers by
  id), so each test asserts what is left on the host afterwards. The daemon also records
  any moment two containers with the same `homelab.system.role` ran at once: Traefik's
  replacement binds the same host ports, and both share the same volumes.
  """

  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments.RouteNetwork
  alias Homelab.Infrastructure
  alias Homelab.Infrastructure.Registry
  alias Homelab.Settings

  @moduletag :capture_log

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    prev_token = System.get_env("TRAEFIK_DNS_API_TOKEN")
    System.put_env("TRAEFIK_DNS_API_TOKEN", "cf-token-xyz")
    prev_url = Application.get_env(:homelab, :self_service_url)
    Application.put_env(:homelab, :self_service_url, "http://homelab-iab:4000")
    prev_domain = Application.get_env(:homelab, :base_domain)
    Application.put_env(:homelab, :base_domain, "example.com")
    prev_creds = Application.get_env(:homelab, :registry_credentials)
    Application.put_env(:homelab, :registry_credentials, {"bob", "s3cret"})
    Application.put_env(:homelab, :await_health_interval_ms, 1)

    on_exit(fn ->
      restore_env("TRAEFIK_DNS_API_TOKEN", prev_token)
      restore_app_env(:self_service_url, prev_url)
      restore_app_env(:base_domain, prev_domain)
      restore_app_env(:registry_credentials, prev_creds)
      Application.delete_env(:homelab, :await_health_interval_ms)
    end)

    {:ok, daemon} =
      Agent.start_link(fn ->
        %{containers: %{}, next: 1, plans: %{}, failing_pulls: %{}, overlap: [], creates: %{}}
      end)

    stub_daemon(daemon)
    %{daemon: daemon}
  end

  @pull_error {:pull_failed, "toomanyrequests: You have reached your pull rate limit"}

  # A Traefik whose Cmd is not the template's, so `ensure_traefik/0` sees drift.
  @old_traefik_cmd ["--providers.docker=true"]

  describe "ensure_traefik/0 replacing a drifted Traefik" do
    test "whose image pull fails leaves the running Traefik running under its name", %{
      daemon: daemon
    } do
      old = add_traefik(daemon)
      fail_pull(daemon, "traefik:v3.6")

      assert {:error, {:pull_failed, "traefik:v3.6", @pull_error}} =
               Infrastructure.ensure_traefik()

      assert [%{id: ^old, name: "homelab-traefik", state: "running"}] = containers(daemon)
    end

    test "whose replacement does not start leaves the running Traefik running", %{
      daemon: daemon
    } do
      old = add_traefik(daemon)

      plan_next(daemon, "homelab-traefik", %{
        start: {:error, {:http_error, 500, %{"message" => "port 443 in use"}}}
      })

      assert {:error, {:create_failed, {:http_error, 500, %{"message" => "port 443 in use"}}}} =
               Infrastructure.ensure_traefik()

      assert [
               %{
                 id: ^old,
                 name: "homelab-traefik",
                 state: "running",
                 restart_policy: %{"Name" => "unless-stopped"}
               }
             ] = containers(daemon)

      assert overlap(daemon) == []
    end

    test "whose replacement exits once started leaves the running Traefik running", %{
      daemon: daemon
    } do
      old = add_traefik(daemon)
      plan_next(daemon, "homelab-traefik", %{exits_after_start: true})

      assert {:error, {:create_failed, {:replacement_not_proven, _new, {:exited, "exited", 1}}}} =
               Infrastructure.ensure_traefik()

      assert [%{id: ^old, name: "homelab-traefik", state: "running"}] = containers(daemon)
    end

    test "is replaced by a running Traefik with the template's Cmd, never beside the old one",
         %{daemon: daemon} do
      old = add_traefik(daemon)

      assert {:ok, :started} = Infrastructure.ensure_traefik()

      assert [%{id: new, name: "homelab-traefik", state: "running", cmd: cmd}] =
               containers(daemon)

      assert new != old
      assert "--providers.docker.network=#{Infrastructure.internal_network()}" in cmd
      assert overlap(daemon) == []
    end

    # A replace the app never finished: the previous Traefik is still set aside under
    # `homelab-traefik-previous`, stopped, and nothing holds the name.
    test "first puts back a Traefik an interrupted replace left set aside", %{daemon: daemon} do
      previous = add_traefik(daemon, name: "homelab-traefik-previous", state: "exited")

      Repo.insert!(%Homelab.Docker.SetAsideContainer{
        container_id: previous,
        name: "homelab-traefik",
        restart_policy: %{"Name" => "unless-stopped"},
        running: true
      })

      assert {:ok, :started} = Infrastructure.ensure_traefik()

      assert [%{name: "homelab-traefik", state: "running"}] = containers(daemon)
      assert overlap(daemon) == []
    end
  end

  # While this is so, a release of any app with a route stops Traefik to try again.
  describe "traefik_up_to_date/0" do
    setup do
      previous = Application.get_env(:homelab, :gateway)
      Application.put_env(:homelab, :gateway, Homelab.Gateways.Traefik)
      on_exit(fn -> restore_app_env(:gateway, previous) end)
    end

    test "is nothing to wait for with another gateway", %{daemon: daemon} do
      add_traefik(daemon)
      Application.put_env(:homelab, :gateway, Homelab.Mocks.Gateway)
      assert Infrastructure.traefik_up_to_date() == :ok
    end

    test "is due for a replacement until one has taken its place", %{daemon: daemon} do
      add_traefik(daemon)
      assert Infrastructure.traefik_up_to_date() == {:error, :due_for_replacement}

      plan_next(daemon, "homelab-traefik", %{start: {:error, :port_in_use}})
      assert {:error, _} = Infrastructure.ensure_traefik()
      assert Infrastructure.traefik_up_to_date() == {:error, :due_for_replacement}

      assert {:ok, :started} = Infrastructure.ensure_traefik()
      assert Infrastructure.traefik_up_to_date() == :ok
    end

    test "is not due when there is none, or it is stopped", %{daemon: daemon} do
      assert Infrastructure.traefik_up_to_date() == :ok
      add_traefik(daemon, state: "exited")
      assert Infrastructure.traefik_up_to_date() == :ok
    end
  end

  describe "ensure_traefik/0 with a stopped Traefik" do
    test "whose image pull fails keeps the stopped container", %{daemon: daemon} do
      old = add_traefik(daemon, state: "exited")
      fail_pull(daemon, "traefik:v3.6")

      assert {:error, {:pull_failed, "traefik:v3.6", @pull_error}} =
               Infrastructure.ensure_traefik()

      assert [%{id: ^old, name: "homelab-traefik"}] = containers(daemon)
    end
  end

  describe "recreate_gateway/0" do
    test "whose image pull fails leaves the running Traefik running under its name", %{
      daemon: daemon
    } do
      old = add_traefik(daemon)
      fail_pull(daemon, "traefik:v3.6")

      assert {:error, {:pull_failed, "traefik:v3.6", @pull_error}} =
               Infrastructure.recreate_gateway()

      assert [%{id: ^old, name: "homelab-traefik", state: "running"}] = containers(daemon)
    end

    test "whose replacement does not start leaves the running Traefik running", %{
      daemon: daemon
    } do
      old = add_traefik(daemon)
      plan_next(daemon, "homelab-traefik", %{start: {:error, :port_in_use}})

      assert {:error, {:create_failed, :port_in_use}} = Infrastructure.recreate_gateway()

      assert [%{id: ^old, name: "homelab-traefik", state: "running"}] = containers(daemon)
      assert overlap(daemon) == []
    end

    test "replaces the running Traefik with a new one", %{daemon: daemon} do
      old = add_traefik(daemon)

      assert {:ok, :started} = Infrastructure.recreate_gateway()

      assert [%{id: new, name: "homelab-traefik", state: "running"}] = containers(daemon)
      assert new != old
      assert overlap(daemon) == []
    end

    # The two share volumes, so the new one is removed and the previous one is put back
    # rather than left beside a container that could be started again.
    test "puts the previous Traefik back when it cannot be removed", %{daemon: daemon} do
      old = add_traefik(daemon)
      fail_remove(daemon, old, {:http_error, 500, %{"message" => "device busy"}})

      assert {:error,
              {:create_failed, {:previous_container_not_removed, ^old, {:http_error, 500, _}}}} =
               Infrastructure.recreate_gateway()

      assert [%{id: ^old, name: "homelab-traefik", state: "running"}] = containers(daemon)
    end
  end

  # The gateway provisioner and the first release after HIAB started.
  describe "two callers that both find Traefik out of date" do
    for {name, second} <- [ensure_traefik: :already_running, recreate_gateway: :started] do
      test "replace it one after the other, when the second calls #{name}/0", %{daemon: daemon} do
        old = add_traefik(daemon)
        test_pid = self()

        hold_first_stop(daemon, fn ->
          send(test_pid, {:stopping, self()})
          receive(do: (:go_on -> :ok))
        end)

        first = asks(fn -> Infrastructure.ensure_traefik() end)
        assert_receive {:stopping, stopper}

        second =
          asks(fn ->
            send(test_pid, :asking)
            apply(Infrastructure, unquote(name), [])
          end)

        assert_receive :asking
        # Long enough for the second to get in the way of the first, if it could.
        refute_receive _anything, 200
        assert creates(daemon, "homelab-traefik") == 1

        send(stopper, :go_on)
        assert Task.await(first) == {:ok, :started}
        assert Task.await(second) == {:ok, unquote(second)}

        assert [%{id: new, name: "homelab-traefik", state: "running"}] = containers(daemon)
        assert new != old
        assert overlap(daemon) == []

        # Each replacement asks for the name twice: it is refused while the previous one has it.
        replacements = if unquote(second) == :started, do: 2, else: 1
        assert creates(daemon, "homelab-traefik") == 2 * replacements
      end
    end
  end

  # A pull can take minutes, and a page may be what asks.
  test "a pull for Traefik keeps nobody else waiting", %{daemon: daemon} do
    old = add_traefik(daemon)
    test_pid = self()

    hold_first_pull(daemon, fn ->
      send(test_pid, {:pulling, self()})
      receive(do: (:go_on -> :ok))
    end)

    first = asks(fn -> Infrastructure.ensure_traefik() end)
    assert_receive {:pulling, puller}

    assert Task.await(asks(fn -> Infrastructure.ensure_traefik() end), 1_000) == {:ok, :started}
    assert [%{id: new, state: "running"}] = containers(daemon)
    assert new != old

    send(puller, :go_on)
    assert Task.await(first) == {:ok, :already_running}
    assert [%{id: ^new}] = containers(daemon)
  end

  # Traefik serves an app over the app's own network, so one that starts without it serves
  # none of the apps until it has been put on their networks.
  describe "the networks of a new Traefik" do
    setup %{daemon: daemon} do
      app =
        insert(:deployment,
          app_template: insert(:app_template, exposure_mode: :public),
          domain: "app.example.com",
          external_id: nil
        )

      gone = "homelab_route_999999"
      Agent.update(daemon, &Map.put(&1, :route_networks, [RouteNetwork.name(app), gone]))

      {:ok, _} = Settings.set("forward_auth_address", "http://homelab_auth_outpost:9000/")

      insert(:deployment,
        tenant: insert(:tenant, slug: "auth"),
        app_template: insert(:app_template, slug: "outpost", exposure_mode: :service),
        domain: nil,
        external_id: "c-outpost"
      )

      %{route: RouteNetwork.name(app)}
    end

    for name <- [:ensure_traefik, :recreate_gateway] do
      test "are joined before it starts, by #{name}/0", %{daemon: daemon, route: route} do
        add_traefik(daemon)

        assert {:ok, :started} = apply(Infrastructure, unquote(name), [])

        assert started_on(daemon, "homelab-traefik") ==
                 Enum.sort([Infrastructure.internal_network(), route, "homelab_tenant_auth"])
      end
    end

    test "do not keep it from starting when one cannot be joined", ctx do
      add_traefik(ctx.daemon)
      Agent.update(ctx.daemon, &Map.put(&1, :unjoinable, ctx.route))

      assert {:error, {:traefik_networks_not_synced, [{network, _reason} | _]}} =
               Infrastructure.ensure_traefik()

      assert network == ctx.route
      assert %{state: "running"} = named(ctx.daemon, "homelab-traefik")
      assert "homelab_tenant_auth" in started_on(ctx.daemon, "homelab-traefik")
    end
  end

  describe "provision_service/1 on a stale container that will not start" do
    test "whose image pull fails keeps the container", %{daemon: daemon} do
      old =
        add_container(daemon, "homelab-pihole", "exited", %{
          "homelab.system" => "true",
          "homelab.system.role" => "dns"
        })

      plan_container(daemon, old, %{start: {:error, {:http_error, 500, %{"message" => "busy"}}}})
      fail_pull(daemon, "pihole/pihole:latest")

      assert {:error, {:pull_failed, "pihole/pihole:latest", @pull_error}} =
               Infrastructure.provision_service("pihole")

      assert [%{id: ^old, name: "homelab-pihole"}] = containers(daemon)
    end

    test "is replaced by a running one once the image is pulled", %{daemon: daemon} do
      old =
        add_container(daemon, "homelab-pihole", "exited", %{
          "homelab.system" => "true",
          "homelab.system.role" => "dns"
        })

      plan_container(daemon, old, %{start: {:error, {:http_error, 500, %{"message" => "busy"}}}})

      assert {:ok, :started} = Infrastructure.provision_service("pihole")

      assert [%{id: new, name: "homelab-pihole", state: "running"}] = containers(daemon)
      assert new != old
    end
  end

  describe "Registry.ensure_registry/0 over a running registry" do
    test "whose image pull fails leaves the running registry running under its name", %{
      daemon: daemon
    } do
      old = add_registry(daemon, "homelab-registry", "registry")
      fail_pull(daemon, "registry:2")

      assert {:error, {:pull_failed, @pull_error}} = Registry.ensure_registry()

      assert %{id: ^old, state: "running"} = named(daemon, "homelab-registry")
    end

    test "whose replacement does not start leaves the running registry running", %{
      daemon: daemon
    } do
      old = add_registry(daemon, "homelab-registry", "registry")
      plan_next(daemon, "homelab-registry", %{start: {:error, :no_space}})

      assert {:error, :no_space} = Registry.ensure_registry()

      assert %{id: ^old, state: "running"} = named(daemon, "homelab-registry")
      assert overlap(daemon) == []
    end

    test "is replaced by a running registry that was given the htpasswd file", %{
      daemon: daemon
    } do
      old = add_registry(daemon, "homelab-registry", "registry")

      assert {:ok, :started} = Registry.ensure_registry()

      assert %{id: new, state: "running", uploads: ["/auth"]} = named(daemon, "homelab-registry")
      assert new != old
      assert overlap(daemon) == []
    end
  end

  describe "Registry.ensure_registry_proxy/0 over a running mirror" do
    test "whose image pull fails leaves the running mirror running", %{daemon: daemon} do
      old = add_registry(daemon, "homelab-registry-proxy", "registry-mirror")
      fail_pull(daemon, "registry:2")

      assert {:error, {:pull_failed, @pull_error}} = Registry.ensure_registry_proxy()

      assert %{id: ^old, state: "running"} = named(daemon, "homelab-registry-proxy")
    end

    # The mirror used to be force-removed by name on a create conflict and the whole
    # provision retried. A removal that failed was ignored, so the create conflicted
    # again, forever.
    test "whose previous container cannot be removed returns that, once", %{daemon: daemon} do
      old = add_registry(daemon, "homelab-registry-proxy", "registry-mirror")
      fail_remove(daemon, old, {:http_error, 500, %{"message" => "device busy"}})

      assert {:error, {:previous_container_not_removed, ^old, {:http_error, 500, _}}} =
               Registry.ensure_registry_proxy()

      assert %{id: ^old, state: "running"} = named(daemon, "homelab-registry-proxy")
      assert creates(daemon, "homelab-registry-proxy") == 2
    end

    test "is replaced by a running mirror", %{daemon: daemon} do
      old = add_registry(daemon, "homelab-registry-proxy", "registry-mirror")

      assert {:ok, :started} = Registry.ensure_registry_proxy()

      assert %{id: new, state: "running"} = named(daemon, "homelab-registry-proxy")
      assert new != old
      assert overlap(daemon) == []
    end
  end

  # --- the daemon ---------------------------------------------------------------

  defp add_traefik(daemon, opts \\ []) do
    add_container(
      daemon,
      Keyword.get(opts, :name, "homelab-traefik"),
      Keyword.get(opts, :state, "running"),
      %{"homelab.system" => "true", "homelab.system.role" => "reverse-proxy"},
      cmd: @old_traefik_cmd,
      env: ["CF_DNS_API_TOKEN=cf-token-xyz"]
    )
  end

  # A process of its own that asks this daemon.
  defp asks(fun) do
    Task.async(fn ->
      Process.put(:docker_client, Homelab.Mocks.DockerClient)
      fun.()
    end)
  end

  # Runs `fun` in the process that stops the next container, before it stops.
  defp hold_first_stop(daemon, fun), do: Agent.update(daemon, &Map.put(&1, :on_stop, fun))

  # Runs `fun` in the process that pulls the next image, before the pull is done.
  defp hold_first_pull(daemon, fun), do: Agent.update(daemon, &Map.put(&1, :on_pull, fun))

  # The networks the container called `name` was on when it was started.
  defp started_on(daemon, name) do
    containers = Agent.get(daemon, & &1.containers)
    {_id, container} = Enum.find(containers, fn {_id, c} -> c.name == name end)
    Enum.sort(container.started_on)
  end

  defp add_registry(daemon, name, role) do
    add_container(daemon, name, "running", %{
      "homelab.system" => "true",
      "homelab.system.role" => role
    })
  end

  defp add_container(daemon, name, state, labels, opts \\ []) do
    Agent.get_and_update(daemon, fn s ->
      id = "c#{s.next}"

      c = %{
        id: id,
        seq: s.next,
        name: name,
        state: state,
        labels: labels,
        cmd: Keyword.get(opts, :cmd, []),
        env: Keyword.get(opts, :env, []),
        restart_policy: %{"Name" => "unless-stopped"},
        network_mode: Infrastructure.internal_network(),
        ports: %{},
        plan: %{},
        uploads: []
      }

      {id, %{s | containers: Map.put(s.containers, id, c), next: s.next + 1}}
    end)
  end

  defp fail_pull(daemon, image),
    do: Agent.update(daemon, &put_in(&1.failing_pulls[image], @pull_error))

  defp fail_remove(daemon, id, error) do
    Agent.update(daemon, fn s ->
      update_in(s.containers[id], &Map.put(&1, :remove_error, error))
    end)
  end

  # How the next container created under `name` behaves.
  defp plan_next(daemon, name, plan), do: Agent.update(daemon, &put_in(&1.plans[name], plan))

  defp plan_container(daemon, id, plan),
    do: Agent.update(daemon, &put_in(&1.containers[id].plan, plan))

  defp containers(daemon) do
    daemon
    |> Agent.get(& &1.containers)
    |> Map.values()
    |> Enum.sort_by(& &1.seq)
    |> Enum.map(&Map.take(&1, [:id, :name, :state, :cmd, :restart_policy, :uploads]))
  end

  defp named(daemon, name), do: Enum.find(containers(daemon), &(&1.name == name))
  defp overlap(daemon), do: Agent.get(daemon, & &1.overlap)
  defp creates(daemon, name), do: Agent.get(daemon, &Map.get(&1.creates, name, 0))

  defp stub_daemon(daemon) do
    stub(Homelab.Mocks.DockerClient, :get, fn path, _opts -> get(daemon, path) end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      post(daemon, String.split(path, ["/", "?"], trim: true), body)
    end)

    stub(Homelab.Mocks.DockerClient, :post_stream, fn "/images/create?fromImage=" <> ref, _opts ->
      image = URI.decode(ref)
      if fun = Agent.get_and_update(daemon, &Map.pop(&1, :on_pull)), do: fun.()

      case Agent.get(daemon, &Map.get(&1.failing_pulls, image)) do
        nil -> :ok
        error -> {:error, error}
      end
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn
      "/containers/" <> rest, _opts ->
        [ref | _] = String.split(rest, "?")
        delete(daemon, ref)

      "/networks/" <> _unused, _opts ->
        {:ok, ""}
    end)

    stub(Homelab.Mocks.DockerClient, :upload_archive, fn ref, path, _tar ->
      Agent.get_and_update(daemon, &upload(&1, ref, path))
    end)
  end

  defp upload(s, ref, path) do
    case find(s, ref) do
      nil -> {not_found(), s}
      c -> {:ok, put_in(s.containers[c.id].uploads, c.uploads ++ [path])}
    end
  end

  defp not_found, do: {:error, {:not_found, %{"message" => "No such container"}}}

  defp find(s, ref), do: Enum.find(Map.values(s.containers), &(&1.id == ref or &1.name == ref))

  defp get(_daemon, "/info"), do: {:ok, %{"Swarm" => %{"LocalNodeState" => "inactive"}}}

  defp get(daemon, "/networks?filters=" <> _route_networks),
    do:
      {:ok,
       for(name <- Agent.get(daemon, &Map.get(&1, :route_networks, [])), do: %{"Name" => name})}

  # Nothing is on a route network that no deployment uses.
  defp get(_daemon, "/containers/json?all=true&filters=" <> _network), do: {:ok, []}
  defp get(_daemon, "/networks/" <> _), do: {:ok, %{"Driver" => "bridge", "Containers" => %{}}}

  defp get(daemon, "/containers/" <> rest) do
    case String.split(rest, ["/", "?"], parts: 3) do
      [ref, "json"] -> inspect_container(daemon, ref)
      # Traefik's stored ACME account: none, as on an install that never had one.
      [_ref, "archive", _query] -> {:error, {:not_found, %{"message" => "no such file"}}}
      [_ref, "logs", _query] -> {:ok, htpasswd_log()}
    end
  end

  defp htpasswd_log do
    line = "bob:$2y$05$abcdefghijklmnopqrstuv"
    <<1, 0, 0, 0, byte_size(line)::32>> <> line
  end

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
           "HostConfig" => %{"RestartPolicy" => c.restart_policy},
           "Config" => %{"Cmd" => c.cmd, "Env" => c.env, "Labels" => c.labels},
           "NetworkSettings" => %{
             "Networks" => Map.new(networks(c), &{&1, %{}}),
             "Ports" => c.ports
           }
         }}
    end
  end

  # Htpasswd's throwaway container: created without a name.
  defp post(daemon, ["containers", "create"], body),
    do: Agent.get_and_update(daemon, &create(&1, "htpasswd-#{&1.next}", body))

  defp post(daemon, ["containers", "create", "name=" <> name], body),
    do: Agent.get_and_update(daemon, &create(&1, name, body))

  defp post(daemon, ["containers", ref, "start"], _body),
    do: Agent.get_and_update(daemon, &start(&1, ref))

  defp post(daemon, ["containers", ref, "stop"], _body) do
    if fun = Agent.get_and_update(daemon, &Map.pop(&1, :on_stop)), do: fun.()

    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil -> {not_found(), s}
        %{state: "running"} = c -> {{:ok, %{}}, put_in(s.containers[c.id].state, "exited")}
        _stopped -> {{:ok, :not_modified}, s}
      end
    end)
  end

  defp post(daemon, ["containers", ref, "wait"], _body) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil -> {not_found(), s}
        c -> {{:ok, %{"StatusCode" => 0}}, put_in(s.containers[c.id].state, "exited")}
      end
    end)
  end

  defp post(daemon, ["containers", ref, "rename", "name=" <> name], _body) do
    Agent.get_and_update(daemon, fn s ->
      cond do
        find(s, name) -> {{:error, {:conflict, %{"message" => "name in use"}}}, s}
        c = find(s, ref) -> {{:ok, %{}}, put_in(s.containers[c.id].name, name)}
        true -> {not_found(), s}
      end
    end)
  end

  defp post(daemon, ["containers", ref, "update"], %{"RestartPolicy" => policy}) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil -> {not_found(), s}
        c -> {{:ok, %{}}, put_in(s.containers[c.id].restart_policy, policy)}
      end
    end)
  end

  defp post(daemon, ["networks", net, "connect"], %{"Container" => ref}) do
    Agent.get_and_update(daemon, fn s ->
      cond do
        s[:unjoinable] == net ->
          {{:error, {:http_error, 403, %{"message" => "refused"}}}, s}

        c = find(s, ref) ->
          {{:ok, %{}}, put_in(s.containers[c.id][:joined], [net | c[:joined] || []])}

        true ->
          {not_found(), s}
      end
    end)
  end

  defp post(_daemon, ["networks", _net, "disconnect"], _body), do: {:ok, %{}}

  defp networks(c), do: Enum.uniq([c.network_mode | c[:joined] || []])

  defp create(s, name, body) do
    creates = Map.update(s.creates, name, 1, &(&1 + 1))
    s = %{s | creates: creates}

    # Bounded so a create retried without end fails the test instead of hanging it.
    if creates[name] > 5, do: raise("#{name} was created #{creates[name]} times")

    if find(s, name) do
      {{:error, {:conflict, %{"message" => "Conflict. The container name is in use"}}}, s}
    else
      id = "c#{s.next}"

      c = %{
        id: id,
        seq: s.next,
        name: name,
        state: "created",
        labels: body["Labels"] || %{},
        cmd: body["Cmd"] || [],
        env: body["Env"] || [],
        restart_policy: get_in(body, ["HostConfig", "RestartPolicy"]),
        network_mode: get_in(body, ["HostConfig", "NetworkMode"]),
        ports: get_in(body, ["HostConfig", "PortBindings"]),
        plan: Map.get(s.plans, name, %{}),
        uploads: []
      }

      {{:ok, %{"Id" => id}},
       %{
         s
         | containers: Map.put(s.containers, id, c),
           next: s.next + 1,
           plans: Map.delete(s.plans, name)
       }}
    end
  end

  defp start(s, ref) do
    case find(s, ref) do
      nil ->
        {not_found(), s}

      %{state: "running"} ->
        {{:ok, :not_modified}, s}

      %{plan: %{start: {:error, _} = error}} ->
        {error, s}

      c ->
        s = record_overlap(s, c)
        state = if c.plan[:exits_after_start], do: "exited", else: "running"
        started = Map.merge(c, %{state: state, started_on: networks(c)})
        {{:ok, %{}}, put_in(s.containers[c.id], started)}
    end
  end

  defp record_overlap(s, c) do
    role = c.labels["homelab.system.role"]

    running =
      s.containers
      |> Map.values()
      |> Enum.filter(
        &(&1.id != c.id and &1.state == "running" and &1.labels["homelab.system.role"] == role)
      )

    if role == nil or running == [],
      do: s,
      else: %{s | overlap: s.overlap ++ [{c.id, Enum.map(running, & &1.id)}]}
  end

  defp delete(daemon, ref) do
    Agent.get_and_update(daemon, fn s ->
      case find(s, ref) do
        nil -> {not_found(), s}
        %{remove_error: error} -> {{:error, error}, s}
        c -> {{:ok, %{}}, %{s | containers: Map.delete(s.containers, c.id)}}
      end
    end)
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, val), do: System.put_env(key, val)

  defp restore_app_env(key, nil), do: Application.delete_env(:homelab, key)
  defp restore_app_env(key, val), do: Application.put_env(:homelab, key, val)
end
