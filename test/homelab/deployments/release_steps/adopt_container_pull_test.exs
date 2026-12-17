defmodule Homelab.Deployments.ReleaseSteps.AdoptContainerPullTest do
  @moduledoc """
  The adoption cutover must not stop the original container before the replacement's
  image is on the host. A runner compensates only steps that COMPLETED, so a cutover
  that stopped the original and then failed its pull left the original stopped, with
  its restart policy set to "no", and nothing to bring it back.
  """

  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.ReleaseSteps.AdoptContainer

  setup :set_mox_global
  setup :verify_on_exit!

  defmodule RecordingOps do
    @behaviour Homelab.Deployments.Migrate.ContainerOps

    @impl true
    def restart_policy(id) do
      send(pid(), {:ops, :restart_policy, id})
      {:ok, "always"}
    end

    @impl true
    def set_restart_policy(id, name) do
      send(pid(), {:ops, :set_restart_policy, id, name})
      :ok
    end

    @impl true
    def stop(id, _timeout) do
      send(pid(), {:ops, :stop, id})
      :ok
    end

    @impl true
    def start(id) do
      send(pid(), {:ops, :start, id})
      :ok
    end

    @impl true
    def env(_id), do: {:ok, %{}}

    @impl true
    def image_env(_image), do: {:ok, %{}}

    @impl true
    def port_bindings(id) do
      send(pid(), {:ops, :port_bindings, id})
      {:ok, []}
    end

    defp pid, do: Application.get_env(:homelab, :adopt_pull_test_pid)
  end

  setup do
    Application.put_env(:homelab, :container_ops, RecordingOps)
    Application.put_env(:homelab, :adopt_pull_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:homelab, :container_ops)
      Application.delete_env(:homelab, :adopt_pull_test_pid)
    end)

    template =
      insert(:app_template,
        source: "adopted",
        image: "myproject-app:latest",
        exposure_mode: :host,
        required_env: [],
        default_env: %{},
        ports: [],
        volumes: []
      )

    deployment =
      insert(:deployment, app_template: template, status: :pending, external_id: nil)

    %{deployment: deployment}
  end

  defp step(deployment) do
    {%Homelab.Deployments.ReleaseStep{
       type: :adopt_container,
       resource_handle: %{"container" => "original", "targets" => [], "service" => "app"}
     }, %{release: nil, deployment: deployment}}
  end

  test "a failed pull leaves the original running with its restart policy untouched", %{
    deployment: deployment
  } do
    pull_failure = {:pull_failed, "myproject-app:latest", :registry_unavailable}

    stub(Homelab.Mocks.Orchestrator, :pull, fn _spec -> {:error, pull_failure} end)
    stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> {:error, pull_failure} end)

    {s, ctx} = step(deployment)

    assert {:error, {:adopt_container_failed, "original", ^pull_failure}} =
             AdoptContainer.run(s, ctx)

    refute_received {:ops, :stop, _}
    refute_received {:ops, :set_restart_policy, _, _}
    assert Deployments.get_deployment!(deployment.id).external_id == nil
  end

  test "the image is pulled before the original is stopped", %{deployment: deployment} do
    test_pid = self()

    stub(Homelab.Mocks.Orchestrator, :pull, fn spec ->
      send(test_pid, {:pulled, spec.image})
      {:ok, "sha256:pulled"}
    end)

    # The replacement runs the image that was pulled, by its id.
    stub(Homelab.Mocks.Orchestrator, :deploy, fn %{image_id: "sha256:pulled"} ->
      {:ok, "managed"}
    end)

    {s, ctx} = step(deployment)
    assert {:ok, %{"external_id" => "managed"}} = AdoptContainer.run(s, ctx)

    {:messages, messages} = Process.info(self(), :messages)
    pulled_at = Enum.find_index(messages, &(&1 == {:pulled, "myproject-app:latest"}))
    stopped_at = Enum.find_index(messages, &(&1 == {:ops, :stop, "original"}))

    assert is_integer(pulled_at)
    assert is_integer(stopped_at)
    assert pulled_at < stopped_at
  end
end
