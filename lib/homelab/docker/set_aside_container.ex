defmodule Homelab.Docker.SetAsideContainer do
  @moduledoc """
  A container `Homelab.Docker.ContainerReplace` set aside while its replacement is
  proven: its id, the name it held, and the restart policy it had before the replace
  turned it off.

  Written before the container is touched and deleted once it is removed or brought
  back, so a row that outlives its replace is one the app stopped part way through.
  The restart policy is kept here because the daemon no longer has it.
  """

  use Ecto.Schema

  @primary_key {:container_id, :string, autogenerate: false}
  schema "set_aside_containers" do
    field :name, :string
    field :restart_policy, :map

    timestamps()
  end
end
