defmodule Homelab.Deployments.LeaseLostError do
  @moduledoc """
  Raised by a write a step handler makes in the middle of its step
  (`Releases.record_step_handle/3`, `Releases.record_step_note/3`) once the runner it runs
  under no longer holds the release's lease. `holder` is whoever holds it now, or nil.

  Raised rather than returned so the handler stops where it is: it has no way to report a
  lost lease through its result, and every write after this one would be refused too.
  `ReleaseRunner` turns it into a stand-down.
  """

  defexception [:release_id, :holder]

  @impl true
  def message(%__MODULE__{release_id: release_id, holder: holder}) do
    "release #{release_id}'s lease is no longer this runner's (held by #{inspect(holder)}); " <>
      "the write was not made"
  end
end
