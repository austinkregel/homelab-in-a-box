defmodule Homelab.Repo.Migrations.AddOwnedIdentityIndexToDnsRecords do
  use Ecto.Migration

  # Two owners cannot hold the same record: removing one owner's would take the other's down
  # at the provider. Only owned rows are indexed, so no row that exists when this runs can
  # stop it. COALESCE because a null priority, weight or port is part of the identity, and
  # Postgres treats nulls as distinct.
  def change do
    create unique_index(
             :dns_records,
             [
               :dns_zone_id,
               :scope,
               :type,
               :name,
               :value,
               "COALESCE(priority, -1)",
               "COALESCE(weight, -1)",
               "COALESCE(port, -1)"
             ],
             where: "owner IS NOT NULL",
             name: :dns_records_owned_identity_index
           )
  end
end
