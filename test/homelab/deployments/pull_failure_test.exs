defmodule Homelab.Deployments.PullFailureTest do
  @moduledoc """
  What a failed image pull does to a deploy, end to end from the deployment row: the
  spec `SpecBuilder` builds, the real `DockerEngine` against a mocked daemon, and a
  registry served by `FakeRegistry` (or a hand-rolled Bypass where a response it does not
  give is needed).

  The rule: a pull that could have fetched the image fails the deploy, with the pull's
  reason, and leaves the running container alone, still named by the deployment's row.
  Only an image no registry has may run from the host's copy.
  """

  # Not async: the Docker Hub cases point `Distribution` at a fake through app env.
  use Homelab.DataCase, async: false

  import Mox
  import Homelab.Factory
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments
  alias Homelab.Deployments.{ImageOrigin, ReleaseRunner, Releases, SpecBuilder}
  alias Homelab.Deployments.ReleaseSteps.PullImage
  alias Homelab.FakeRegistry
  alias Homelab.Orchestrators.DockerEngine
  alias Homelab.Registries.Distribution
  alias HomelabWeb.DeploymentLive.OverviewTab

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  @pull_reason {:registry_unavailable, "pull refused"}

  # The daemon: the pull fails with `@pull_reason`, the host holds the image when
  # `host_holds?`, and every container-touching call is reported to the test so it can
  # prove the running container was never stopped, removed or replaced.
  defp daemon(host_holds?) do
    test_pid = self()

    stub(Homelab.Mocks.DockerClient, :post_stream, fn path, _opts ->
      send(test_pid, {:pull, path})
      {:error, @pull_reason}
    end)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/images/" <> _ = path, _opts ->
        send(test_pid, {:image_inspect, path})
        if host_holds?, do: {:ok, %{"Id" => "sha256:old"}}, else: {:error, {:not_found, "no"}}

      # No replace was left unfinished: there is no `<name>-previous` container.
      "/containers/" <> _, _opts ->
        {:error, {:not_found, "no such container"}}

      # A plain Engine, not part of a swarm.
      "/services", _opts ->
        {:error, {:http_error, 503, %{"message" => "This node is not a swarm manager."}}}

      _path, _opts ->
        {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :post, fn path, _body, _opts ->
      send(test_pid, {:container_call, path})

      if String.starts_with?(path, "/containers/create"),
        do: {:ok, %{"Id" => "new-container"}},
        else: {:ok, %{}}
    end)

    stub(Homelab.Mocks.DockerClient, :delete, fn path, _opts ->
      send(test_pid, {:container_call, path})
      {:ok, %{}}
    end)
  end

  defp registry_serving(repo, tag) do
    FakeRegistry.start(%{
      repo => %{tags: [tag], manifests: %{tag => %{digest: "sha256:aa", body: %{}}}}
    })
  end

  defp deployment_running(template_attrs, deployment_attrs \\ %{}) do
    template = insert(:app_template, Map.merge(%{volumes: [], ports: []}, template_attrs))

    insert(
      :deployment,
      Map.merge(
        %{app_template: template, status: :running, external_id: "old-container"},
        deployment_attrs
      )
    )
    |> then(&Deployments.get_deployment!(&1.id))
  end

  defp deploy(deployment) do
    {:ok, spec} = SpecBuilder.build(deployment)
    DockerEngine.deploy(spec)
  end

  defp origin(deployment), do: Repo.get!(AppTemplate, deployment.app_template_id).image_origin

  defp refute_container_touched do
    refute_received {:container_call, _}
  end

  describe "an image a registry serves" do
    test "an adopted app fails the deploy when the pull fails, though the host holds a copy" do
      registry = registry_serving("team/app", "1.0")
      image = "#{registry.host}/team/app:1.0"
      deployment = deployment_running(%{source: "adopted", image: image})
      daemon(true)

      assert {:error, {:pull_failed, ^image, @pull_reason}} = deploy(deployment)

      refute_container_touched()
      assert origin(deployment) == :registry
    end

    test "a Workbench build pushed to the self-hosted registry fails the same way" do
      registry = registry_serving("homelab-built/tool", "v1")
      image = "#{registry.host}/homelab-built/tool:v1"
      deployment = deployment_running(%{source: "built", image: image})
      daemon(true)

      assert {:error, {:pull_failed, ^image, @pull_reason}} = deploy(deployment)

      refute_container_touched()
      assert origin(deployment) == :registry
    end

    test "a template recorded as :registry fails without asking the registry again" do
      registry = registry_serving("team/app", "1.0")
      Bypass.down(registry.bypass)
      image = "#{registry.host}/team/app:1.0"
      deployment = deployment_running(%{image: image, image_origin: :registry})
      daemon(true)

      assert {:error, {:pull_failed, ^image, @pull_reason}} = deploy(deployment)
      refute_container_touched()
    end
  end

  describe "a version change" do
    # The version picker writes `image_override`, and an override names the ref the
    # operator wants. Even on a template whose own image is host-only, a failed pull of
    # the new version must not deploy the old one.
    test "fails loudly through image_override, even on a host-only template" do
      registry = registry_serving("team/app", "2.0")
      new_image = "#{registry.host}/team/app:2.0"

      deployment =
        deployment_running(
          %{source: "adopted", image: "#{registry.host}/team/app:1.0", image_origin: :host_only},
          %{image_override: new_image}
        )

      daemon(true)

      assert {:ok, spec} = SpecBuilder.build(deployment)
      assert spec.image_source == :registry

      assert {:error, {:pull_failed, ^new_image, @pull_reason}} = DockerEngine.deploy(spec)

      refute_container_touched()
      # Nothing about the override was probed or recorded on the template.
      refute_received {:registry_request, _, _, _, _}
      assert origin(deployment) == :host_only
    end
  end

  describe "an image no registry has" do
    test "deploys the host's copy, and records that it is host-only" do
      registry = FakeRegistry.start(%{})
      image = "#{registry.host}/myproject-app:latest"
      deployment = deployment_running(%{source: "adopted", image: image})
      daemon(true)

      assert {:ok, "new-container"} = deploy(deployment)
      assert origin(deployment) == :host_only
    end

    test "fails when the host does not hold it either" do
      registry = FakeRegistry.start(%{})
      image = "#{registry.host}/myproject-app:latest"
      deployment = deployment_running(%{source: "adopted", image: image})
      daemon(false)

      assert {:error, {:pull_failed, ^image, @pull_reason}} = deploy(deployment)
      refute_container_touched()
    end

    test "a recorded host-only image deploys with its registry unreachable" do
      registry = FakeRegistry.start(%{})
      Bypass.down(registry.bypass)
      image = "#{registry.host}/myproject-app:latest"
      deployment = deployment_running(%{image: image, image_origin: :host_only})
      daemon(true)

      assert {:ok, "new-container"} = deploy(deployment)
    end
  end

  describe "a registry that cannot be checked" do
    test "an unreachable registry fails the deploy and records nothing" do
      registry = FakeRegistry.start(%{})
      Bypass.down(registry.bypass)
      image = "#{registry.host}/team/app:1.0"
      deployment = deployment_running(%{source: "adopted", image: image})
      daemon(true)

      assert {:error,
              {:pull_failed, ^image, @pull_reason, {:registry_check_failed, {:unreachable, _}}}} =
               deploy(deployment)

      refute_container_touched()
      assert origin(deployment) == nil
    end

    test "a 5xx is not an answer" do
      bypass = Bypass.open()

      Bypass.stub(bypass, :any, :any, fn conn ->
        Plug.Conn.resp(conn, 503, "unavailable")
      end)

      image = "localhost:#{bypass.port}/team/app:1.0"
      deployment = deployment_running(%{source: "adopted", image: image})
      daemon(true)

      assert {:error,
              {:pull_failed, ^image, @pull_reason, {:registry_check_failed, {:http_error, 503}}}} =
               deploy(deployment)

      refute_container_touched()
      assert origin(deployment) == nil
    end
  end

  describe "the deployment's failure" do
    # The old container is untouched, so the row keeps saying it is running and keeps
    # naming it. The failure is the release's: rolled back with the pull's reason, and
    # the Overview shows that reason while the previous version keeps serving.
    test "a failed pull leaves the deployment running and the Overview says why" do
      registry = registry_serving("team/app", "1.0")
      image = "#{registry.host}/team/app:1.0"
      deployment = deployment_running(%{source: "adopted", image: image}, %{domain: nil})
      daemon(true)

      stub(Homelab.Mocks.Orchestrator, :pull, &DockerEngine.pull/1)

      stub(Homelab.Mocks.Orchestrator, :get_service, fn "old-container" ->
        {:ok, %{id: "old-container", state: :running}}
      end)

      Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
      on_exit(fn -> Application.delete_env(:homelab, :ingress_proxy_ensurer) end)

      step = %Homelab.Deployments.ReleaseStep{
        type: :pull_image,
        resource_handle: %{"deployment_id" => deployment.id}
      }

      assert {:error, {:image_not_pulled, id, {:pull_failed, ^image, @pull_reason}}} =
               PullImage.run(step, %{release: nil, deployment: deployment})

      assert id == deployment.id
      refute_container_touched()

      {:ok, release} = Deployments.reconverge_release(deployment)

      assert {:cancel, {:rolled_back, message}} =
               ReleaseRunner.run(release.id, owner: "pull-failure-test")

      assert message =~ "pull_failed"
      assert message =~ "pull refused"
      refute_container_touched()

      after_release = Deployments.get_deployment!(deployment.id)
      assert after_release.status == :running
      assert after_release.external_id == "old-container"

      overview =
        render_component(&OverviewTab.tab/1,
          admin?: true,
          deployment: after_release,
          driving_release: Releases.driving_release(deployment.id),
          step_subjects: %{},
          tls: :no_domain,
          readiness: [],
          resource_stats: nil
        )
        |> LazyHTML.from_fragment()

      notice = LazyHTML.query(overview, "#last-deploy-failed")
      assert LazyHTML.text(notice) =~ "pull refused"
      assert LazyHTML.text(notice) =~ "The previous version is still running."
      assert LazyHTML.text(LazyHTML.query(overview, "#overview-state")) =~ "Running"
    end
  end

  describe "ImageOrigin.probe/1" do
    test "a bare image id is host-only without asking anyone" do
      id = "sha256:" <> String.duplicate("a", 64)
      assert {:ok, :host_only} = ImageOrigin.probe(id)
    end

    test "a manifest the registry serves is :registry; a 404 is :host_only" do
      registry = registry_serving("team/app", "1.0")

      assert {:ok, :registry} = ImageOrigin.probe("#{registry.host}/team/app:1.0")
      assert {:ok, :host_only} = ImageOrigin.probe("#{registry.host}/team/app:9.9")
      assert {:ok, :host_only} = ImageOrigin.probe("#{registry.host}/team/other:1.0")
    end

    test "Docker Hub's anonymous 401 for a name with no registry host is :host_only" do
      bypass = manifest_status_registry(401)

      Application.put_env(:homelab, Distribution,
        docker_hub_url: "http://localhost:#{bypass.port}"
      )

      on_exit(fn -> Application.delete_env(:homelab, Distribution) end)

      assert {:ok, :host_only} = ImageOrigin.probe("myproject-app")
    end

    test "Docker Hub's 403 is not an answer" do
      bypass = manifest_status_registry(403)

      Application.put_env(:homelab, Distribution,
        docker_hub_url: "http://localhost:#{bypass.port}"
      )

      on_exit(fn -> Application.delete_env(:homelab, Distribution) end)

      assert {:error, {:unauthorized, 403}} = ImageOrigin.probe("myproject-app")
    end

    test "a 401 from a named registry host is not an answer: it may be a private repo" do
      bypass = manifest_status_registry(401)

      assert {:error, {:unauthorized, 401}} =
               ImageOrigin.probe("localhost:#{bypass.port}/team/private:1.0")
    end
  end

  # A registry that needs no token and answers every manifest HEAD with `status`.
  defp manifest_status_registry(status) do
    bypass = Bypass.open()

    Bypass.stub(bypass, :any, :any, fn
      %{request_path: "/v2/"} = conn -> Plug.Conn.resp(conn, 200, "{}")
      conn -> Plug.Conn.resp(conn, status, ~s({"errors":[{"code":"UNAUTHORIZED"}]}))
    end)

    bypass
  end
end
