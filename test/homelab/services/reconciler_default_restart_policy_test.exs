defmodule Homelab.Services.ReconcilerDefaultRestartPolicyTest do
  @moduledoc """
  A running container created while `on-failure` was the default restart policy gets the
  current default, live, when its deployment has no policy of its own.
  """
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Backups.Hold
  alias Homelab.Services.Reconciler

  @moduletag :capture_log

  @on_failure %{"Name" => "on-failure", "MaximumRetryCount" => 3}

  setup :set_mox_global
  setup :verify_on_exit!

  # The reconciler runs in its own process, so the orchestrator and the Docker client are
  # the app's for these tests; they are put back after.
  setup do
    orchestrator = Application.fetch_env!(:homelab, :orchestrator)
    docker_client = Application.get_env(:homelab, :docker_client)
    Application.put_env(:homelab, :orchestrator, Homelab.Orchestrators.DockerEngine)
    Application.put_env(:homelab, :docker_client, Homelab.Mocks.DockerClient)

    on_exit(fn ->
      Application.put_env(:homelab, :orchestrator, orchestrator)
      Application.put_env(:homelab, :docker_client, docker_client)
    end)
  end

  # A daemon with one container per id, in `status`, on `policy`. Reports every inspect and
  # every request that changes something.
  defp daemon(containers) do
    test_pid = self()

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/containers/json?" <> _, _opts ->
        {:ok,
         for {id, {status, _policy}} <- containers do
           %{
             "Id" => id,
             "Names" => ["/#{id}"],
             "State" => status,
             "Status" => if(status == "running", do: "Up 2 hours", else: "Exited (0) 1 hour ago"),
             "Labels" => %{"homelab.managed" => "true"}
           }
         end}

      "/services", _opts ->
        {:error, {:http_error, 503, "This node is not a swarm manager."}}

      "/containers/" <> rest, _opts ->
        id = String.trim_trailing(rest, "/json")
        send(test_pid, {:inspected, id})
        {status, policy} = Map.fetch!(containers, id)

        {:ok,
         %{
           "Id" => id,
           "State" => %{"Status" => status, "Running" => status == "running"},
           "HostConfig" => %{"RestartPolicy" => policy}
         }}
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, body, _opts ->
      send(test_pid, {:posted, path, body})
      {:ok, %{}}
    end)
  end

  defp app!(id, attrs \\ []) do
    insert(
      :deployment,
      Keyword.merge(
        [
          app_template: insert(:app_template, health_check: %{}),
          status: :running,
          external_id: id,
          domain: nil
        ],
        attrs
      )
    )
  end

  defp passes!(count) do
    start_supervised!({Reconciler, interval: :manual})
    for _ <- 1..count, do: :ok = Reconciler.sync_now()
  end

  test "is updated in place and never restarted, and looked at once" do
    daemon(%{"old" => {"running", @on_failure}, "new" => {"running", %{"Name" => "always"}}})
    app!("old")
    app!("new")

    passes!(3)

    assert_received {:posted, "/containers/old/update",
                     %{"RestartPolicy" => %{"Name" => "unless-stopped"}}}

    refute_received {:posted, _, _}

    for id <- ["old", "new"] do
      assert_received {:inspected, ^id}
      refute_received {:inspected, ^id}
    end
  end

  test "is left as it is when On failure was chosen for the app" do
    daemon(%{"chosen" => {"running", @on_failure}})
    app!("chosen", restart_policy_override: "on-failure")

    passes!(2)

    refute_received {:posted, _, _}
  end

  # The daemon would start it at its own next start: a job that has finished, or an app that
  # was stopped with `docker stop`.
  test "is left as it is when it is not running" do
    daemon(%{"finished" => {"exited", @on_failure}})
    app!("finished", status: :stopped)

    passes!(2)

    refute_received {:posted, _, _}
  end

  # The hold recorded the policy it will put back.
  test "is left as it is while a backup holds the app, and updated after" do
    daemon(%{"held" => {"running", @on_failure}})
    app = app!("held")
    {:ok, hold} = Hold.acquire(app, :backup)

    passes!(2)
    refute_received {:posted, _, _}

    {:ok, []} = Hold.release(hold)
    :ok = Reconciler.sync_now()
    assert_received {:posted, "/containers/held/update", _}
  end
end
