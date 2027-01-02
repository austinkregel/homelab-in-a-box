defmodule Homelab.Deployments.DeployFailureOfInstallTest do
  @moduledoc "What an operator is told about the step an install failed at."
  use Homelab.DataCase, async: true

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.Deployments.DeployFailure

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    %{id: insert(:deployment, app_template: insert(:app_template, name: "Notes")).id}
  end

  defp pull(reason), do: {:image_not_pulled, 1, {:pull_failed, "notes:2", reason}}

  test "an image that can't be pulled, with what Docker said", _context do
    for {reason, said} <- [
          {{:pull_failed, "manifest unknown"}, "Docker said: manifest unknown"},
          {{:not_found, %{"message" => "no such image"}},
           "Docker answered HTTP 404: no such image"},
          {{:http_error, 500, %{"message" => "no such host"}},
           "Docker answered HTTP 500: no such host"},
          {{:connection_error, %Req.TransportError{reason: :econnrefused}},
           "Could not connect to the Docker daemon: connection refused."}
        ] do
      assert DeployFailure.describe_install(pull(reason)) ==
               "notes:2 could not be pulled. " <> said
    end
  end

  test "an image whose registry could not be asked either" do
    reason =
      {:image_not_pulled, 1,
       {:pull_failed, "notes:2", {:pull_failed, "timeout"}, {:registry_check_failed, :nxdomain}}}

    assert DeployFailure.describe_install(reason) ==
             "notes:2 could not be pulled, and HIAB could not ask its registry for it: " <>
               ":nxdomain. Docker said: timeout"
  end

  test "a container that can't be started, by the name of its app", %{id: id} do
    assert DeployFailure.describe_install({:deploy_failed, id, {:http_error, 500, "no space"}}) ==
             "Notes could not be started. Docker answered HTTP 500: no space"
  end

  test "a container that does not come up, as for any deploy", %{id: id} do
    stub(Homelab.Mocks.DockerClient, :get, fn _path, _opts -> {:error, :timeout} end)

    for reason <- [{:stopped_before_up, id, :exited}, {:health_timeout, id}] do
      assert "Notes did not come up: " <> _ = text = DeployFailure.describe(reason)
      assert DeployFailure.describe_install(reason) == text
    end
  end

  test "an address no DNS provider took", %{id: id} do
    assert DeployFailure.describe_install({:publish_dns_failed, id, ["Cloudflare answered 403"]}) ==
             "Its address was not written to DNS: Cloudflare answered 403"
  end

  test "what could not be removed again" do
    assert DeployFailure.describe_install(
             {:install_volumes_not_deleted, ["Docker refused the delete"]}
           ) ==
             "Its volumes were not deleted: Docker refused the delete"

    assert DeployFailure.describe_install(
             {:dns_deletion_failed, [{"notes.example.com", "refused"}]}
           ) ==
             "Its DNS records were not deleted: notes.example.com: refused"
  end

  test "a sentence stays one, and anything else is not lost" do
    assert DeployFailure.describe_install("Authentik refused.") == "Authentik refused."
    assert DeployFailure.describe_install({:odd, 1}) == "It stopped with {:odd, 1}."
  end
end
