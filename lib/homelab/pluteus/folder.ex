defmodule Homelab.Pluteus.Folder do
  @moduledoc "A folder of the host that Pluteus reads, in `Homelab.Pluteus.Install`."

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :name, :string
    field :host_path, :string
    field :days, :integer, default: 180
  end

  def changeset(folder, attrs) do
    folder
    |> cast(attrs, [:name, :host_path, :days])
    |> validate_required([:name, :host_path, :days])
    |> validate_format(:name, ~r/\A[a-z0-9][a-z0-9-]*\z/, message: "only a-z, 0-9 and -")
    |> validate_format(:host_path, ~r{\A/.*[^/]}, message: "must be an absolute path")
    |> validate_number(:days, greater_than: 0)
  end
end
