defmodule Homelab.Repo.Migrations.IndexActivityOfStackInstalls do
  use Ecto.Migration

  # `Homelab.CuratedStack.last_failure/1` looks for the newest entry about a stack each time
  # a page that offers it opens, and hardly any entry is about one.
  def change do
    create index(:activity_logs, ["(metadata->>'stack')", :inserted_at],
             where: "metadata->>'stack' IS NOT NULL",
             name: :activity_logs_stack_index
           )
  end
end
