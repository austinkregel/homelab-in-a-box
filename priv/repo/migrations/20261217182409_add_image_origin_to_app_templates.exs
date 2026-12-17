defmodule Homelab.Repo.Migrations.AddImageOriginToAppTemplates do
  use Ecto.Migration

  def change do
    alter table(:app_templates) do
      # "registry" or "host_only"; NULL until it has been established.
      add :image_origin, :string
    end
  end
end
