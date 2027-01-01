defmodule Homelab.Repo.Migrations.AllowOneAuthentikInstallAtATime do
  use Ecto.Migration

  # HIAB has one sign-in provider, so of two installs that start at once only one may go on.
  # Other stacks can be installed in several spaces at once.
  def change do
    create unique_index(:releases, ["(plan->>'stack')"],
             where:
               "plan->>'stack' = 'authentik' " <>
                 "AND status IN ('planning', 'provisioning', 'rolling_back')",
             name: :releases_one_active_authentik_install
           )
  end
end
