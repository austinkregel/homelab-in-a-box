defmodule Homelab.Repo.Migrations.WidenNotificationTitleToText do
  use Ecto.Migration

  # A title names the app it is about ("Backup failed: <name>"), and an app's name may be
  # up to 255 characters on its own, so varchar(255) could not hold every title.
  def change do
    alter table(:notifications) do
      modify :title, :text, null: false, from: {:string, null: false}
    end
  end
end
