defmodule Homelab.Deployments.SecretsOnDeployTest do
  @moduledoc """
  Generated and adopted credentials must reach the container on EVERY deploy path.

  A container that is created without its database password, or with an empty one, is worse
  than one that is not created: a datastore with an initialised data dir rejects the app's
  login, or the app takes its store for a new install's, and either error surfaces from
  inside the app. So the values are merged in `SpecBuilder.build/2`, which every way of
  deploying goes through, and one that cannot be read refuses the deploy.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory
  import Mox

  alias Homelab.Deployments
  alias Homelab.Deployments.{Environment, EnvVar, ReleaseStep, SpecBuilder}
  alias Homelab.Deployments.ReleaseSteps.DeployContainer
  alias Homelab.Test.PulledImage

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    deployment = insert(:deployment, status: :running, external_id: "c1")
    :ok = Environment.put_platform(deployment.id, "MYSQL_PASSWORD", "s3cret-generated")

    %{deployment: Deployments.get_deployment!(deployment.id)}
  end

  defp env(deployment) do
    {:ok, spec} = SpecBuilder.build(Deployments.get_deployment!(deployment.id))
    spec.env
  end

  test "the spec every deploy path builds carries the deployment's secrets", ctx do
    assert env(ctx.deployment)["MYSQL_PASSWORD"] == "s3cret-generated"
  end

  test "a generated credential wins over the template's default", ctx do
    template = ctx.deployment.app_template

    template
    |> Ecto.Changeset.change(default_env: %{"MYSQL_PASSWORD" => "changeme"})
    |> Repo.update!()

    assert env(ctx.deployment)["MYSQL_PASSWORD"] == "s3cret-generated"
  end

  test "what the operator puts in its place is used, and HIAB does not put it back", ctx do
    {:ok, _} =
      Deployments.update_deployment(ctx.deployment, %{env: %{"MYSQL_PASSWORD" => "rotated"}})

    assert env(ctx.deployment)["MYSQL_PASSWORD"] == "rotated"

    assert {:error, {:operator_value, "MYSQL_PASSWORD"}} =
             Environment.put_platform(ctx.deployment.id, "MYSQL_PASSWORD", "generated-again")

    assert env(ctx.deployment)["MYSQL_PASSWORD"] == "rotated"
  end

  describe "a value the key does not open" do
    setup ctx do
      Repo.update_all(from(v in EnvVar, where: v.deployment_id == ^ctx.deployment.id),
        set: [value: "from-another-key"]
      )

      :ok
    end

    test "refuses the spec and names the variable", ctx do
      assert SpecBuilder.build(Deployments.get_deployment!(ctx.deployment.id)) ==
               {:error, {:undecryptable_env, ["MYSQL_PASSWORD"]}}
    end

    test "deploys nothing", ctx do
      stub(Homelab.Mocks.Orchestrator, :deploy, fn _spec -> flunk("deployed") end)

      deploy = %{
        release: PulledImage.release(ctx.deployment),
        deployment: Deployments.get_deployment!(ctx.deployment.id)
      }

      log =
        capture_log(fn ->
          assert {:error, reason} =
                   DeployContainer.run(%ReleaseStep{resource_handle: %{}}, deploy)

          assert inspect(reason) =~ "MYSQL_PASSWORD"
          refute inspect(reason) =~ "from-another-key"
        end)

      refute log =~ "from-another-key"
    end

    test "is replaced by entering it again", ctx do
      {:ok, _} =
        Deployments.update_deployment(ctx.deployment, %{env: %{"MYSQL_PASSWORD" => "again"}})

      assert env(ctx.deployment)["MYSQL_PASSWORD"] == "again"
    end
  end

  test "an empty list of variables that is loaded already is used without a query", ctx do
    # The spec tests without a database rely on this: an explicit [] means "this deployment
    # has none", where not-loaded means look them up.
    assert {:ok, spec} = SpecBuilder.build(%{ctx.deployment | env_vars: []})
    refute Map.has_key?(spec.env, "MYSQL_PASSWORD")
  end
end
