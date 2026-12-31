defmodule Homelab.Backups.ForgottenArchive do
  @moduledoc """
  An archive whose record an operator deleted from the history. The archive stays at the
  destination, and `Homelab.Backups.Inventory` does not record it again.
  """
  use Ecto.Schema

  schema "forgotten_archives" do
    field :archive_key, :string

    timestamps(updated_at: false)
  end
end
