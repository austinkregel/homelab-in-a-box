defmodule Homelab.Authentik.Install do
  @moduledoc """
  What is asked before Authentik is installed: its space, its address, and the email address
  of its first administrator. Also the one certificates are registered with, when HIAB has
  none: nobody can sign in at Authentik without a certificate.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Homelab.{Authentik, Config, Infrastructure, SignInProvider}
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
    field :acme_email, :string
  end

  @doc "The install with what HIAB suggests: a new space, a free address, and `email`."
  def new(email \\ nil), do: %__MODULE__{domain: AppAddress.suggest(@host), email: email}

  @doc "Whether it has to ask for the address certificates are registered with."
  def asks_acme_email?, do: is_nil(Infrastructure.acme_email()) and not Authentik.certificates?()

  def changeset(install, attrs) do
    emails = if asks_acme_email?(), do: [:email, :acme_email], else: [:email]

    install
    |> cast(attrs, emails)
    |> validate_required(emails)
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
  `{:error, changeset}` when an answer is refused. The address for certificates is HIAB's
  from then on, whatever becomes of the install.
  """
  def run(attrs) do
    changeset = changeset(new(), attrs)

    with {:ok, install} <- apply_action(changeset, :insert),
         :ok <- keep_acme_email(install.acme_email, changeset) do
      Authentik.install(%{
        space: Answers.space(install.space, @space),
        domain: install.domain,
        email: install.email
      })
    end
  end

  defp keep_acme_email(nil, _changeset), do: :ok

  defp keep_acme_email(email, changeset) do
    case Infrastructure.put_acme_email(email) do
      {:ok, _email} ->
        :ok

      {:error, :invalid_email} ->
        changeset
        |> add_error(:acme_email, "is not an email address")
        |> apply_action(:insert)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Why Authentik was not installed, as a sentence."
  def describe(:linked), do: SignInProvider.describe(:linked, Roles.name())
  def describe(:installing), do: "An Authentik is being installed already."

  def describe(:no_dns_token) do
    "HIAB has no Cloudflare token, so it can't get a certificate for its address. Set " <>
      "TRAEFIK_DNS_API_TOKEN in .env and start HIAB again. Once setup is finished, you can " <>
      "also enter it in Settings, under DNS & Domains."
  end

  def describe(:no_certificates) do
    "HIAB can't get a certificate for its address yet: #{Config.base_domain()} is not in DNS. " <>
      "Add it there, then try again."
  end

  def describe({:volumes_exist, names}) do
    "An earlier Authentik left volumes in that space, and its database has a password HIAB no " <>
      "longer has. Choose another space, or delete them in Storage if you do not need what " <>
      "is in them: #{Enum.join(names, ", ")}."
  end

  def describe(%Ecto.Changeset{} = refused), do: Homelab.Settings.describe_refusal(refused)
  def describe(reason), do: Answers.describe(reason, Roles)
end
