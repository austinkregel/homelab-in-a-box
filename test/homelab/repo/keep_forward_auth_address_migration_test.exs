defmodule Homelab.Repo.KeepForwardAuthAddressMigrationTest do
  @moduledoc """
  The migration that writes down the forward auth address an install with apps on SSO was
  using without having set one.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Ecto.Migration.Runner
  alias Homelab.{Config, Repo, Settings}

  @path "priv/repo/migrations/20270101033033_keep_forward_auth_address_of_sso_apps.exs"
  @migration Homelab.Repo.Migrations.KeepForwardAuthAddressOfSsoApps
  @old_default "http://authentik-proxy:9000/outpost.goauthentik.io/auth/nginx"

  setup_all do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(Path.expand(@path, File.cwd!()))
    :ok
  end

  setup do
    Settings.reset_cache()
    on_exit(&Settings.reset_cache/0)
  end

  # The app warms its cache after it has migrated.
  defp migrate do
    Runner.run(Repo, [], 1, @migration, :forward, :up, :up, log: false)
    Settings.reset_cache()
    Settings.warm_cache()
  end

  test "an app on SSO keeps the address it was sent to" do
    insert(:deployment, exposure_mode_override: "sso_protected")
    migrate()
    assert Config.forward_auth_address() == @old_default
  end

  test "so does one that is on SSO through its template" do
    template = insert(:app_template, exposure_mode: :sso_protected)
    insert(:deployment, app_template: template, exposure_mode_override: nil)
    migrate()
    assert Config.forward_auth_address() == @old_default
  end

  test "a blank address counts as none" do
    {:ok, _} = Settings.set("forward_auth_address", " ")
    insert(:deployment, exposure_mode_override: "sso_protected")
    migrate()
    assert Config.forward_auth_address() == @old_default
  end

  test "an address set by hand stays" do
    {:ok, _} = Settings.set("forward_auth_address", "http://authelia:9091/api/verify")
    insert(:deployment, exposure_mode_override: "sso_protected")
    migrate()
    assert Config.forward_auth_address() == "http://authelia:9091/api/verify"
  end

  test "an install without an app on SSO has none" do
    template = insert(:app_template, exposure_mode: :sso_protected)
    insert(:deployment, app_template: template, exposure_mode_override: "private")
    migrate()
    assert Config.forward_auth_address() == nil
  end
end
