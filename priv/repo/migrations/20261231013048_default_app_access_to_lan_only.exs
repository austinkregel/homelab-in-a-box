defmodule Homelab.Repo.Migrations.DefaultAppAccessToLanOnly do
  use Ecto.Migration

  # SSO needs a forward-auth service that HIAB does not provide, so an app deployed with
  # the old default answered with an error page. The default is now the LAN allowlist.
  #
  # A saved template carries the default from when it was saved, and the next deploy of
  # that app opens on it. Two kinds are left as they are: one that a deployment inherits
  # its access from, because that would change who can open a running app, and one from a
  # compose file, whose access was chosen when it was imported.
  def up do
    alter table(:app_templates) do
      modify :exposure_mode, :string, null: false, default: "private"
    end

    execute("""
    UPDATE app_templates AS t
       SET exposure_mode = 'private'
     WHERE t.exposure_mode = 'sso_protected'
       AND t.source IS DISTINCT FROM 'compose'
       AND NOT EXISTS (
             SELECT 1 FROM deployments AS d
              WHERE d.app_template_id = t.id
                AND COALESCE(d.exposure_mode_override, '') = '')
    """)
  end

  # Which templates were SSO before is not recorded, so only the column default goes back.
  def down do
    alter table(:app_templates) do
      modify :exposure_mode, :string, null: false, default: "sso_protected"
    end
  end
end
