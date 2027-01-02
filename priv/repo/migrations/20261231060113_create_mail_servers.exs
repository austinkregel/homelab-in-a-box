defmodule Homelab.Repo.Migrations.CreateMailServers do
  use Ecto.Migration

  def change do
    create table(:mail_servers) do
      # Always true, and unique: the mail ports of the host can be published once.
      add :singleton, :boolean, null: false, default: true
      add :deployment_id, references(:deployments, on_delete: :delete_all), null: false
      add :domain, :string, null: false
      add :inbox, :string, null: false
      add :set_up_at, :utc_datetime
      add :certificate_name, :string
      add :certificate_expires_at, :utc_datetime
      add :certificate_error, :text
      add :exemption_error, :text

      timestamps(type: :utc_datetime)
    end

    create unique_index(:mail_servers, [:singleton])
    create constraint(:mail_servers, :singleton_is_true, check: "singleton")
    create unique_index(:mail_servers, [:deployment_id])

    create table(:mail_passwords) do
      add :deployment_id, references(:deployments, on_delete: :delete_all), null: false
      add :account, :string, null: false
      # Encrypted by Homelab.Crypto, which finds it through Homelab.Crypto.StoredValues.
      add :value, :text, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:mail_passwords, [:deployment_id, :account])
  end
end
