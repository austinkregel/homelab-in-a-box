defmodule Homelab.Repo.Migrations.ClearStoredDefaultRestartPolicy do
  use Ecto.Migration

  # Every settings save stored the restart policy in effect, so a stored `on-failure` is
  # mostly the default of the time and not a choice. It is cleared, and the deployment
  # follows the default. Two kinds are known to be more than that and are left as they are:
  #
  #   * an adopted one: its adoption step recorded the policy of the original container.
  #   * one from a compose file with no `reconfigure` release: only the file's own
  #     `restart:` can have stored a policy there. A change of the settings, the environment
  #     or the volumes each plans such a release, and none records which of them it was.
  def up do
    execute("""
    UPDATE deployments AS d
       SET restart_policy_override = NULL
     WHERE d.restart_policy_override = 'on-failure'
       AND NOT EXISTS (
             SELECT 1 FROM release_steps AS s
              WHERE s.type = 'adopt_container'
                AND s.resource_handle->>'deployment_id' = d.id::text
                AND COALESCE(s.resource_handle->>'original_restart_policy', '') <> '')
       AND NOT (
             EXISTS (
               SELECT 1 FROM app_templates AS t
                WHERE t.id = d.app_template_id AND t.source = 'compose')
             AND NOT EXISTS (
               SELECT 1 FROM releases AS r
                WHERE r.plan->>'kind' = 'reconfigure'
                  AND (r.deployment_id = d.id
                       OR EXISTS (
                         SELECT 1 FROM release_steps AS s
                          WHERE s.release_id = r.id
                            AND s.resource_handle->>'deployment_id' = d.id::text))))
    """)
  end

  # Which deployments had it stored is not recorded.
  def down, do: :ok
end
