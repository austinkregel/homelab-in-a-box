defmodule Homelab.Observability.StackMember do
  @moduledoc """
  The deployment that plays one part in the observability stack
  (`Homelab.Observability.StackRoles`). The row goes with its deployment.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Homelab.Observability.StackRoles

  @type t :: %__MODULE__{}

  schema "observability_stack_members" do
    field :role, Ecto.Enum, values: StackRoles.all()
    field :config_digest, :string

    belongs_to :stack, Homelab.Observability.Stack
    belongs_to :deployment, Homelab.Deployments.Deployment

    timestamps(type: :utc_datetime)
  end

  def changeset(member, attrs) do
    member
    |> cast(attrs, [:role, :config_digest])
    |> validate_required([:role, :stack_id, :deployment_id])
    |> unique_constraint([:stack_id, :role])
    |> unique_constraint(:deployment_id)
  end
end
