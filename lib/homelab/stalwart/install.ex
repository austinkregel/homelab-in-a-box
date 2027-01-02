defmodule Homelab.Stalwart.Install do
  @moduledoc """
  What is asked before Stalwart is installed: its space, the domain it takes mail for, its
  address, and the account that gets the mail no other account does.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Homelab.{Config, Networking, Stalwart}
  alias Homelab.CuratedStack.Answers
  alias Homelab.Networking.{AppAddress, Hostname}
  alias Homelab.Stalwart.{Roles, Server}

  @slug "mail"
  @fields [:space, :mail_domain, :domain, :inbox]

  @primary_key false
  embedded_schema do
    field :space, :string, default: Answers.new_space()
    field :mail_domain, :string
    field :domain, :string
    # The address suggested for the mail domain that was chosen before. An address that still
    # is this one was not typed, so it follows the domain.
    field :suggested, :string
    field :inbox, :string, default: "inbox"
  end

  @doc "The install with what HIAB suggests: a new space, and an address in the first zone."
  def new do
    case mail_domains() do
      [] ->
        %__MODULE__{}

      [first | _] ->
        %__MODULE__{mail_domain: first, domain: address(first), suggested: address(first)}
    end
  end

  def changeset(install, attrs) do
    install
    |> cast(attrs, [:suggested | @fields])
    |> update_change(:domain, &Hostname.normalize/1)
    |> update_change(:inbox, &String.downcase/1)
    |> suggest_address()
    |> validate_required(@fields -- [:mail_domain])
    |> validate_required([:mail_domain], message: "needs a DNS zone. Add one under Domains")
    |> Answers.validate_space(Roles)
    |> validate_change(:mail_domain, &validate_mail_domain/2)
    |> validate_format(:inbox, ~r/\A[a-z0-9]+([._-][a-z0-9]+)*\z/,
      message: "can have letters, digits, dots and dashes"
    )
    |> validate_length(:inbox, max: 64)
    |> validate_exclusion(:inbox, [Server.admin()], message: "is the administrator's account")
    |> AppAddress.validate(:domain)
    |> validate_change(:domain, &validate_own_certificate/2)
  end

  defp suggest_address(changeset) do
    domain = get_field(changeset, :mail_domain)

    if domain && get_field(changeset, :domain) == get_field(changeset, :suggested),
      do: change(changeset, domain: address(domain), suggested: address(domain)),
      else: changeset
  end

  # A wildcard for the mail domain covers one label under it, and not two.
  defp address(domain) do
    host = "mail.#{domain}"
    if Config.wildcard_domain_of(host), do: "server.#{host}", else: host
  end

  defp validate_mail_domain(:mail_domain, domain) do
    if domain in mail_domains(), do: [], else: [mail_domain: "is not a DNS zone HIAB knows"]
  end

  defp validate_own_certificate(:domain, host) do
    case Config.wildcard_domain_of(host) do
      nil -> []
      parent -> [domain: "is covered by the wildcard certificate for *.#{parent}"]
    end
  end

  @doc "The domains to choose from: HIAB's DNS zones."
  @spec mail_domains() :: [String.t()]
  def mail_domains, do: Enum.map(Networking.list_dns_zones(), & &1.name)

  @doc "The spaces to choose from, as `{label, value}`."
  def space_options, do: Answers.space_options(Roles, @slug)

  @doc """
  Installs Stalwart as `attrs` say. Returns what `Homelab.Stalwart.install/1` does, or
  `{:error, changeset}` when an answer is refused.
  """
  def run(attrs, _user) do
    with {:ok, install} <- new() |> changeset(attrs) |> apply_action(:insert) do
      Stalwart.install(%{
        space: Answers.space(install.space, @slug),
        host: install.domain,
        domain: install.mail_domain,
        inbox: install.inbox
      })
    end
  end

  @doc "What to say once the release is under way."
  def installed(%{space: space}) do
    "Installing Stalwart in #{space.name}. When it is done, Settings › Mail has its passwords " <>
      "and what to enter in an app."
  end

  @doc "Why Stalwart was not installed, as a sentence."
  def describe({:volumes_exist, names}) do
    "An earlier Stalwart left its mail in that space. Choose another space, or delete it in " <>
      "Storage if you do not need what is in it: #{Enum.join(names, ", ")}."
  end

  def describe(reason) when reason in [:stack_in_space, :space_not_found],
    do: Answers.describe(reason, Roles)

  def describe({:connection_error, _} = reason), do: Answers.describe(reason, Roles)
  def describe(reason), do: Stalwart.describe(reason)
end
