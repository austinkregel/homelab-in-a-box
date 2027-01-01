defmodule Homelab.Repo.Migrations.KeepForwardAuthAddressOfSsoApps do
  use Ecto.Migration

  # Without a forward auth address the apps on SSO used to be sent to this one, which the
  # operator can have given a container of that name. It was the default and now has to be
  # set, so an install that has apps on SSO and relies on it gets it as its setting.
  def up do
    execute("""
    INSERT INTO system_settings (key, value, encrypted, category, inserted_at, updated_at)
    SELECT 'forward_auth_address',
           'http://authentik-proxy:9000/outpost.goauthentik.io/auth/nginx',
           false, 'auth', NOW(), NOW()
     WHERE EXISTS (
             SELECT 1
               FROM deployments AS d
               LEFT JOIN app_templates AS t ON t.id = d.app_template_id
              WHERE COALESCE(NULLIF(d.exposure_mode_override, ''), t.exposure_mode)
                    = 'sso_protected')
    ON CONFLICT (key) DO UPDATE
       SET value = EXCLUDED.value, encrypted = false, updated_at = NOW()
     WHERE TRIM(COALESCE(system_settings.value, '')) = ''
    """)
  end

  # Whether the operator or this set it is not recorded.
  def down, do: :ok
end
