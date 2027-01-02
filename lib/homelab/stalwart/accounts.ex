defmodule Homelab.Stalwart.Accounts do
  @moduledoc """
  The accounts of the mail server, and which of them gets the mail no other does. Stalwart
  keeps both, so they are asked for and changed there.
  """

  alias Homelab.Stalwart.{Cli, Plan, Server}

  @type t :: %{catch_all: String.t() | nil, addresses: [String.t()]}

  @doc "The address of every account, and the one that is the catch-all."
  @spec read(Server.t()) :: {:ok, t()} | {:error, term()}
  def read(%Server{domain: domain} = server) do
    with {:ok, login} <- Server.login(server),
         {:ok, domains} <- query(server, login, "Domain", ["name", "catchAllAddress"]),
         {:ok, accounts} <- query(server, login, "Account", ["emailAddress"]) do
      catch_all = Enum.find_value(domains, &(&1["name"] == domain && &1["catchAllAddress"]))

      {:ok,
       %{
         catch_all: catch_all,
         addresses: Enum.sort(for %{"emailAddress" => a} <- accounts, do: a)
       }}
    end
  end

  @doc "Makes `address`, one of `t:t/0`, the catch-all."
  @spec put_catch_all(Server.t(), String.t()) :: :ok | {:error, term()}
  def put_catch_all(%Server{} = server, address) do
    with {:ok, login} <- Server.login(server),
         do: Cli.apply(server.deployment.external_id, login, Plan.catch_all(server, address))
  end

  defp query(server, login, object, fields),
    do: Cli.query(server.deployment.external_id, login, object, fields)
end
