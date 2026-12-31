defmodule Homelab.Repo.DefaultAppAccessMigrationTest do
  @moduledoc """
  The migration that moves saved templates off the old SSO default, and the ones it has to
  leave alone.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Ecto.Migration.Runner
  alias Homelab.Repo

  @path "priv/repo/migrations/20261231013048_default_app_access_to_lan_only.exs"
  @migration Homelab.Repo.Migrations.DefaultAppAccessToLanOnly

  # `mix test` runs `ecto.migrate` first, which already defines the module; requiring the
  # file again would redefine it.
  setup_all do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(Path.expand(@path, File.cwd!()))
    :ok
  end

  defp migrate, do: Runner.run(Repo, [], 1, @migration, :forward, :up, :up, log: false)

  defp access(template), do: Repo.reload!(template).exposure_mode

  test "a template nothing is deployed from moves to LAN only" do
    template = insert(:app_template, exposure_mode: :sso_protected, source: "curated")
    seeded = insert(:app_template, exposure_mode: :sso_protected, source: nil)

    migrate()

    assert access(template) == :private
    assert access(seeded) == :private
  end

  test "a deployment with its own access keeps it, and its template moves" do
    template = insert(:app_template, exposure_mode: :sso_protected, source: "curated")

    deployment =
      insert(:deployment, app_template: template, exposure_mode_override: "sso_protected")

    migrate()

    assert access(template) == :private
    assert Repo.reload!(deployment).exposure_mode_override == "sso_protected"
  end

  test "a template that a deployment inherits its access from is left alone" do
    template = insert(:app_template, exposure_mode: :sso_protected, source: "curated")
    insert(:deployment, app_template: template, exposure_mode_override: "public")
    insert(:deployment, app_template: template, exposure_mode_override: nil)

    migrate()

    assert access(template) == :sso_protected
  end

  test "a template from a compose file is left alone" do
    template = insert(:app_template, exposure_mode: :sso_protected, source: "compose")

    migrate()

    assert access(template) == :sso_protected
  end

  test "other access modes are left alone" do
    templates =
      for mode <- [:public, :private, :service, :host, :host_network],
          do: {mode, insert(:app_template, exposure_mode: mode, source: "curated")}

    migrate()

    for {mode, template} <- templates, do: assert(access(template) == mode)
  end
end
