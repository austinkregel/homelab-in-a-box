defmodule Homelab.Repo.Migrations.AddCreateSentAtToDnsRecords do
  use Ecto.Migration

  def change do
    alter table(:dns_records) do
      add :create_sent_at, :utc_datetime
    end
  end
end
