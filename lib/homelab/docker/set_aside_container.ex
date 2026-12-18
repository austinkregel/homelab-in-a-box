defmodule Homelab.Docker.SetAsideContainer do
  @moduledoc """
  A container `Homelab.Docker.ContainerReplace` set aside while its replacement is
  proven: its id, the name it held, the restart policy it had before the replace
  turned it off, and whether it was running.

  Written before the container is touched and deleted once it is removed or brought
  back, so a row that outlives its replace is one the app stopped part way through.
  The restart policy and the running state are kept here because the daemon no longer
  has them: the replace stopped the container and turned its policy off. `running` is
  nil on a row written before it was recorded.
  """

  use Ecto.Schema

  @primary_key {:container_id, :string, autogenerate: false}
  schema "set_aside_containers" do
    field :name, :string
    field :restart_policy, :map
    field :running, :boolean

    timestamps()
  end
end
