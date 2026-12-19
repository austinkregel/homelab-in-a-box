defmodule Homelab.Backups.Mount do
  @moduledoc """
  What was behind one of an app's mounts when HIAB last looked (`Homelab.Backups.Contents`).

  Kept for one question: is this folder still where it was? A folder on a network share
  reads as an ordinary empty folder of the host's own disk while the share is not mounted.
  Only having seen the share there before tells the two apart.
  """

  use Ecto.Schema

  schema "backup_mounts" do
    field :container_path, :string
    field :source, :string
    field :storage, Ecto.Enum, values: [:disk, :network, :memory]
    field :filesystem, :string

    belongs_to :deployment, Homelab.Deployments.Deployment

    timestamps()
  end
end
