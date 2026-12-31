defmodule Homelab.Backups.ReadError do
  @moduledoc """
  Raised while an archive is being read back (`Homelab.Backups.Archive.read/4`), when
  what the destination holds is not what was written, or when it does not give it:
  `{:read_failed, reason}`. `reason` is the term `Homelab.Backups.Failure` describes.
  """

  defexception [:reason]

  @impl true
  def message(%{reason: reason}), do: "the archive could not be read back: #{inspect(reason)}"
end
