defmodule Homelab.Repo.Migrations.AddSrvFieldsAndOwnerToDnsRecords do
  use Ecto.Migration

  # `priority` belongs to MX, and `priority`, `weight` and `port` to SRV. `owner` names the
  # feature that keeps a set of records in step, such as "mail_domain:7", and is null for a
  # record an app's deploy or the operator wrote.
  def change do
    alter table(:dns_records) do
      add :priority, :integer
      add :weight, :integer
      add :port, :integer
      add :owner, :string
    end
  end
end
