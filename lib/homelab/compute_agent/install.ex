defmodule Homelab.ComputeAgent.Install do
  @moduledoc """
  What is asked before compute-agent-server is installed: its space, its address, its client
  at the identity provider, who administers it, and the token its agents have.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Homelab.ComputeAgent
  alias Homelab.ComputeAgent.Roles
  alias Homelab.CuratedStack.Answers
  alias Homelab.Networking.AppAddress

  @slug "compute-agent"

  @primary_key false
  embedded_schema do
    field :space, :string, default: Answers.new_space()
    field :domain, :string
    field :oidc_issuer, :string, default: "https://aut.hair"
    field :oidc_client_id, :string
    field :oidc_client_secret, :string, redact: true
    field :admin_permission, :string
    field :agent_token, :string, redact: true
  end

  @doc "The install with what HIAB suggests: a new space, and a free address."
  def new, do: %__MODULE__{domain: AppAddress.suggest(@slug)}

  def changeset(install, attrs) do
    install
    |> Answers.changeset(attrs, Roles)
    |> cast(attrs, [:admin_permission, :agent_token])
    |> update_change(:admin_permission, &(&1 && String.trim(&1)))
    |> update_change(:agent_token, &(&1 && String.trim(&1)))
    |> validate_required([:admin_permission])
  end

  @doc "The addresses the client at the identity provider has to allow for `domain`."
  @spec redirect_addresses(String.t() | nil) :: [{String.t(), String.t()}]
  def redirect_addresses(domain),
    do: Answers.addresses(domain, [{"Redirect address", Roles.callback_path()}])

  @doc "The spaces to choose from, as `{label, value}`."
  def space_options, do: Answers.space_options(Roles, @slug)

  @doc """
  Installs it as `attrs` say. Returns what `Homelab.ComputeAgent.install/1` does, or
  `{:error, changeset}` when an answer is refused.
  """
  def run(attrs, _user) do
    with {:ok, install} <- new() |> changeset(attrs) |> apply_action(:insert) do
      install
      |> Map.take([:admin_permission, :agent_token])
      |> Map.merge(Answers.opts(install, @slug))
      |> ComputeAgent.install()
    end
  end

  @doc "What to say once the release is under way."
  def installed(%{space: space}) do
    "Installing compute-agent-server in #{space.name}. Its agents need AUTH_TOKEN, which is " <>
      "in its environment."
  end

  @doc "Why it was not installed, as a sentence."
  def describe({:volumes_exist, names}) do
    "An earlier compute-agent-server left volumes in that space. Choose another space, or " <>
      "delete them in Storage if you do not need what is in them: #{Enum.join(names, ", ")}."
  end

  def describe(reason), do: Answers.describe(reason, Roles)
end
