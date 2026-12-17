defmodule HomelabWeb.Api.V1.ErrorJSON do
  # Same traversal the LiveViews use — see `Homelab.ChangesetErrors`. This one keeps
  # the field-keyed map, because a JSON client wants to know WHICH field was refused.
  def render("error.json", %{changeset: changeset}) do
    %{errors: Homelab.ChangesetErrors.to_map(changeset)}
  end

  def render("error.json", %{status: status, message: message}) do
    %{errors: %{detail: message, status: status}}
  end
end
