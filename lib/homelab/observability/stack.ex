defmodule Homelab.Observability.Stack do
  @moduledoc """
  The observability stack HIAB sends to: the space it runs in, whether HIAB uses it, and
  how long it keeps data. There is one or none.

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
    |> validate_required([:enabled, :retention_days, :tenant_id])
    |> validate_number(:retention_days, greater_than: 0, less_than_or_equal_to: 3650)
    |> unique_constraint(:singleton, message: "there is already an observability stack")
  end
end
