defmodule Homelab.Authentik.Install do
  @moduledoc """
  What is asked before Authentik is installed: its space, its address, and the email address
  of its first administrator.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Homelab.{Authentik, Config, SignInProvider}
  alias Homelab.Authentik.Roles
  alias Homelab.CuratedStack.Answers
  alias Homelab.Networking.AppAddress

  # What a new space and the address are called after.
  @space "identity"
  @host "id"

  @primary_key false
  embedded_schema do
    field :space, :string, default: Answers.new_space()
    field :domain, :string
    field :email, :string
  end

  @doc "The install with what HIAB suggests: a new space, a free address, and `email`."
  def new(email \\ nil), do: %__MODULE__{domain: AppAddress.suggest(@host), email: email}

  def changeset(install, attrs) do
    install
    |> cast(attrs, [:email])
    |> update_change(:email, &(&1 && String.trim(&1)))
    |> validate_required([:email])
    |> validate_format(:email, ~r/\A[^\s@]+@[^\s@]+\.[^\s@.]+\z/,
      message: "is not an email address"
    )
    |> Answers.place(attrs, Roles)
    |> validate_change(:domain, &validate_covered/2)
  end

  # Authentik checks the apps on SSO by a cookie for the base domain, which a browser takes
  # only from an address under it.
  defp validate_covered(:domain, domain) do
    base = Config.base_domain()

    if String.ends_with?(domain, "." <> base),
      do: [],
      else: [domain: {"has to be under %{base}", base: base}]
  end

  @doc "The spaces to choose from, as `{label, value}`."
  def space_options, do: Answers.space_options(Roles, @space)

  @doc """
  Installs Authentik as `attrs` say. Returns what `Homelab.Authentik.install/1` does, or
  `{:error, changeset}` when an answer is refused.
  """
  def run(attrs) do
    with {:ok, install} <- new() |> changeset(attrs) |> apply_action(:insert) do
      Authentik.install(%{
        space: Answers.space(install.space, @space),
        domain: install.domain,
        email: install.email
      })
    end
  end

  @doc "Why Authentik was not installed, as a sentence."
  def describe(:linked), do: SignInProvider.describe(:linked, Roles.name())
  def describe(:installing), do: "An Authentik is being installed already."

  def describe(:no_certificates) do
    "HIAB can't get a certificate for its address yet. The base domain has to be in DNS, and " <>
      "the certificate email has to be set."
  end

  def describe({:volumes_exist, names}) do
    "An earlier Authentik left volumes in that space, and its database has a password HIAB no " <>
      "longer has. Choose another space, or delete them in Storage if you do not need what " <>
      "is in them: #{Enum.join(names, ", ")}."
  end

  def describe(reason), do: Answers.describe(reason, Roles)
end
