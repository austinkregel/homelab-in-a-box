defmodule Homelab.Repo.ClearStoredDefaultRestartPolicyMigrationTest do
  @moduledoc """
  The migration that clears a stored `on-failure`, and the deployments whose `on-failure`
  is known to have come from a compose file or from the container they were adopted from.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Ecto.Migration.Runner
  alias Homelab.Deployments.Releases
  alias Homelab.Repo

  @path "priv/repo/migrations/20261231162529_clear_stored_default_restart_policy.exs"
  @migration Homelab.Repo.Migrations.ClearStoredDefaultRestartPolicy

  # `mix test` runs `ecto.migrate` first, which already defines the module; requiring the
  # file again would redefine it.
  setup_all do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(Path.expand(@path, File.cwd!()))
    :ok
  end

  defp migrate, do: Runner.run(Repo, [], 1, @migration, :forward, :up, :up, log: false)

  defp policy(deployment), do: Repo.reload!(deployment).restart_policy_override

  defp deployment(source, policy) do
    insert(:deployment,
      app_template: insert(:app_template, source: source),
      restart_policy_override: policy
    )
  end

  # Finished, because a deployment has one active release at most.
  defp plan!(anchor, steps, plan) do
    {:ok, release} = Releases.plan_release(anchor, steps, plan: plan)
    {:ok, _} = Releases.transition_release(release, :running, [:planning])
  end

  defp adopted_with(deployment, original_policy) do
    plan!(
      deployment,
      [
        %{
          type: :adopt_container,
          resource_handle: %{
            "deployment_id" => deployment.id,
            "original_restart_policy" => original_policy
          }
        }
      ],
      %{}
    )
  end

  test "a stored on-failure is cleared, saved from the settings page or not" do
    saved = deployment("curated", "on-failure")
    plan!(saved, [%{type: :app_container}], %{"kind" => "reconfigure"})
    never_deployed = deployment("seeded", "on-failure")

    migrate()

    assert policy(saved) == nil
    assert policy(never_deployed) == nil
  end

  test "the other policies, and none, are left alone" do
    others =
      for policy <- ["no", "always", "unless-stopped", nil],
          do: {policy, deployment("curated", policy)}

    migrate()

    for {policy, deployment} <- others, do: assert(policy(deployment) == policy)
  end

  test "an adopted app keeps the policy of the container it was adopted from" do
    adopted = deployment("adopted", "on-failure")
    adopted_with(adopted, "on-failure")
    plan!(adopted, [%{type: :app_container}], %{"kind" => "reconfigure"})

    migrate()

    assert policy(adopted) == "on-failure"
  end

  test "an adopted app whose original had no policy recorded follows the default" do
    adopted = deployment("adopted", "on-failure")
    adopted_with(adopted, nil)

    migrate()

    assert policy(adopted) == nil
  end

  test "an app from a compose file keeps it while its settings were never saved" do
    imported = deployment("compose", "on-failure")
    plan!(imported, [%{type: :app_container}], %{"kind" => "start"})

    migrate()

    assert policy(imported) == "on-failure"
  end

  test "an app from a compose file whose settings were saved follows the default" do
    saved = deployment("compose", "on-failure")
    plan!(saved, [%{type: :app_container}], %{"kind" => "reconfigure"})

    donor = deployment("compose", nil)
    child = deployment("compose", "on-failure")

    plan!(
      donor,
      [%{type: :app_container, resource_handle: %{"deployment_id" => child.id}}],
      %{"kind" => "reconfigure"}
    )

    migrate()

    assert policy(saved) == nil
    assert policy(child) == nil
  end
end
