defmodule Homelab.CuratedStack.Answers do
  @moduledoc """
  The answers that the install forms of the `Homelab.CuratedStack`s have in common: the
  space, the address, and the client at the identity provider.

  A form has the fields `fields/0` names, all strings.
  """

  import Ecto.Changeset

  alias Homelab.{CuratedStack, Storage}
  alias Homelab.Deployments.StackRows
  alias Homelab.Networking.{AppAddress, Hostname}

  @new_space "new"
  @client [:domain, :oidc_issuer, :oidc_client_id, :oidc_client_secret]

  @doc "The value of `space` that stands for one to create."
  def new_space, do: @new_space

  @doc "The fields that `changeset/3` casts and requires."
  def fields, do: [:space | @client]

  @doc "Casts and checks the common fields of an install of `stack`."
  @spec changeset(struct(), map(), module()) :: Ecto.Changeset.t()
  def changeset(install, attrs, stack) do
    install
    |> cast(attrs, @client)
    |> validate_required(@client)
    |> validate_change(:oidc_issuer, &validate_issuer/2)
    |> place(attrs, stack)
  end

  @doc "Casts and checks the space and the address only."
  @spec place(struct() | Ecto.Changeset.t(), map(), module()) :: Ecto.Changeset.t()
  def place(install, attrs, stack) do
    install
    |> cast(attrs, [:space, :domain])
    |> update_change(:domain, &Hostname.normalize/1)
    |> validate_required([:space, :domain])
    |> validate_space(stack)
    |> AppAddress.validate(:domain)
  end

  @doc "Checks that the chosen `space` is a new one, or one `stack` can go into."
  @spec validate_space(Ecto.Changeset.t(), module()) :: Ecto.Changeset.t()
  def validate_space(changeset, stack) do
    validate_change(changeset, :space, fn :space, id ->
      if id == @new_space or
           Enum.any?(CuratedStack.installable_spaces(stack), &(to_string(&1.id) == id)),
         do: [],
         else: [space: "is not a space #{stack.name()} can go into"]
    end)
  end

  defp validate_issuer(:oidc_issuer, issuer) do
    case URI.new(issuer) do
      {:ok, %URI{scheme: "https", host: host}}
      when is_binary(host) and host != "" ->
        []

      _ ->
        [oidc_issuer: "is not an https:// address"]
    end
  end

  @doc "The spaces to choose from, as `{label, value}`. A new one is called after `slug`."
  @spec space_options(module(), String.t()) :: [{String.t(), String.t()}]
  def space_options(stack, slug) do
    [
      {"New space: #{StackRows.new_space(slug).name}", @new_space}
      | Enum.map(CuratedStack.installable_spaces(stack), &{&1.name, to_string(&1.id)})
    ]
  end

  @doc "The common answers of a valid `install`, as `Homelab.CuratedStack.install/2` takes them."
  @spec opts(struct(), String.t()) :: map()
  def opts(install, slug),
    do: install |> Map.take(@client) |> Map.put(:space, space(install.space, slug))

  @doc "The chosen `space`, as `Homelab.CuratedStack.install/2` takes it."
  @spec space(String.t(), String.t()) :: map() | integer()
  def space(@new_space, slug), do: StackRows.new_space(slug)
  def space(id, _slug), do: String.to_integer(id)

  @doc """
  The address of each of `paths`, given as `{label, path}`, at `domain`. None while the
  domain is not a hostname.
  """
  @spec addresses(String.t() | nil, [{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def addresses(domain, paths) do
    if Hostname.valid?(domain) do
      base = "https://#{Hostname.normalize(domain)}"
      for {label, path} <- paths, do: {label, base <> path}
    else
      []
    end
  end

  @doc "Why `stack` was not installed, as a sentence."
  @spec describe(term(), module()) :: String.t()
  def describe(:stack_in_space, stack), do: "That space already has #{stack.name()}."
  def describe(:space_not_found, _stack), do: "That space no longer exists."
  def describe({:connection_error, _} = reason, _), do: Storage.volume_names_error(reason)
  def describe(reason, _stack) when is_binary(reason), do: reason
  def describe(reason, _stack), do: "It stopped with #{inspect(reason)}."
end
