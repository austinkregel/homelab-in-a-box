defmodule Homelab.Observability.Stack do
  @moduledoc """
  The observability stack HIAB sends to: the space it runs in, whether HIAB uses it, and
  how long HIAB has it keep data. There is one or none.

  `retention_days` is nil when HIAB made none of the apps that store data: each of them has
  a retention of its own.

  Which deployment plays which part is in `Homelab.Observability.StackMember`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Homelab.Observability.StackMember

  @type t :: %__MODULE__{}

  schema "observability_stacks" do
    field :singleton, :boolean, default: true
    field :enabled, :boolean, default: true
    field :retention_days, :integer

    belongs_to :tenant, Homelab.Tenants.Tenant
    belongs_to :linked_by, Homelab.Accounts.User
    has_many :members, StackMember

    timestamps(type: :utc_datetime)
  end

  def changeset(stack, attrs) do
    stack
    |> cast(attrs, [:enabled, :retention_days])
    |> validate_required([:enabled, :tenant_id])
    |> validate_number(:retention_days, greater_than: 0, less_than_or_equal_to: 3650)
    |> unique_constraint(:singleton, message: "there is already an observability stack")
  end
end
