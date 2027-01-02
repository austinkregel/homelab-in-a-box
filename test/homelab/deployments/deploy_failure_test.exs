defmodule Homelab.Deployments.DeployFailureTest do
  @moduledoc """
  What an operator reads when the container of a deploy did not come up.
  """
  use Homelab.DataCase, async: true

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments.DeployFailure

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)

    stub(Homelab.Mocks.DockerClient, :get, fn
      "/services", _opts -> {:error, {:http_error, 503, %{"message" => "not a swarm manager"}}}
      "/containers/json?all=true", _opts -> {:ok, []}
    end)

    media = insert(:tenant, slug: "media", name: "Media")
    template = insert(:app_template, slug: "web", name: "Web", default_env: %{})
    %{media: media, web: insert(:deployment, tenant: media, app_template: template)}
  end

  for {why, says} <- [
        {{:exited, "exited", 4}, "its new container exited with code 4."},
        {{:restarted, 2}, "its new container stopped and Docker started it again."},
        {{:unhealthy, nil},
         "its new container was still unhealthy when the time for it was over."},
        {{:unhealthy, "curl: (7)"}, "Its health check said: curl: (7)."},
        {{:health, "starting"}, "its new container had not passed its health check"},
        {{:running_since, "2026-01-01"}, "its new container had not run for long enough"},
        {{:not_running, "created"}, "its new container is created."}
      ] do
    test "a new container: #{inspect(why)}", %{web: web} do
      reason = {:replacement_not_proven, "new", unquote(Macro.escape(why))}
      text = DeployFailure.describe({:deploy_failed, web.id, reason})
      assert text =~ "Web did not come up: "
      assert text =~ unquote(says)
      refute text =~ "{:"
    end
  end

  test "the only container of a first deploy", %{web: web} do
    for {reason, says} <- [
          {{:stopped_before_up, web.id, :failed}, "its container started and stopped again."},
          {{:restarted_before_up, web.id}, "its container stopped and Docker started it again."},
          {{:health_timeout, web.id}, "its container was not up, or not healthy, when"}
        ],
        do: assert(DeployFailure.describe(reason) =~ "Web did not come up: " <> says)
  end

  test "the text the orchestrator gave, as it is", %{web: web} do
    message = ~s(The route "172.16.0.0/12 dev eth0" covers all of 172.16.0.0/17.)
    assert DeployFailure.describe({:deploy_failed, web.id, message}) == message
    assert DeployFailure.describe({:adopt_deploy_failed, web.id, message}) == message

    assert DeployFailure.describe({:deploy_failed, web.id, message, :timeout}) ==
             message <> " Its previous container could not be looked at: :timeout"
  end

  test "nothing about a failure of another kind", %{web: web} do
    assert DeployFailure.describe({:deploy_failed, web.id, :image_not_found, :timeout}) == nil
    assert DeployFailure.describe({:deploy_failed, web.id, {:pull_failed, "web:1", "no"}}) == nil
    assert DeployFailure.describe(:timeout) == nil
  end

  test "what its settings name, for an app behind a VPN container too", %{media: media} do
    home = insert(:tenant, slug: "home", name: "Home")
    donor = insert(:deployment, tenant: home, app_template: insert(:app_template, slug: "vpn"))
    env = %{"UPSTREAM" => "http://homelab_media_web"}
    template = insert(:app_template, slug: "sonarr", name: "Sonarr", default_env: env)

    behind =
      insert(:deployment, tenant: home, app_template: template, network_parent_id: donor.id)

    text = DeployFailure.describe({:health_timeout, behind.id})
    assert text =~ "Sonarr did not come up: "
    assert text =~ "name Web in #{media.name} (homelab_media_web)."
    assert text =~ "change that first, then press Start."
  end

  test "is said all the same when Docker does not say who names whom", %{web: web} do
    stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, :timeout} end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert DeployFailure.describe({:stopped_before_up, web.id, :failed}) ==
                 "Web did not come up: its container started and stopped again."
      end)

    assert log =~ "is not known"
  end
end
