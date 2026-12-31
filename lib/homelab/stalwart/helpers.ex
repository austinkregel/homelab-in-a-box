defmodule Homelab.Stalwart.Helpers do
  @moduledoc """
  The helper containers of the mail server. While they are there they hold its passwords or
  the key of its certificate, and two of them hold its volumes, so none may outlive its work.

  Each is removed by the code that made it. When HIAB dies in between, or that code is
  stopped, the container stays. One kind is used by one process at a time, so a container of
  that kind that is there when the turn of a process comes was left, and is removed first.
  Helpers of other features have other labels and are not looked at.
  """

  alias Homelab.Docker.{Client, HelperContainer}

  @setup "mail-setup"
  @certificate "mail-certificate"
  @cli "stalwart-cli"

  @type purpose :: String.t()

  @doc "The label of a start of Stalwart that takes its settings."
  def setup, do: @setup

  @doc "The label of the copy of the certificate."
  def certificate, do: @certificate

  @doc "The label of a run of Stalwart's CLI."
  def cli, do: @cli

  @doc """
  Runs `fun`, which makes helpers for `purpose` and removes them, once no other process does
  that and none is left. A process that ends lets the next one go on.
  """
  @spec with_none_left(purpose(), (-> result)) ::
          result | {:error, {:mail_helpers_not_removed, term()}}
        when result: term()
  def with_none_left(purpose, fun) do
    :global.trans(
      {{__MODULE__, purpose}, self()},
      fn -> with :ok <- remove(purpose), do: fun.() end,
      [node()]
    )
  end

  @doc "Removes the ones that were left, of every kind."
  @spec remove_all() :: :ok | {:error, {:mail_helpers_not_removed, term()}}
  def remove_all do
    Enum.reduce_while([@setup, @certificate, @cli], :ok, fn purpose, :ok ->
      case with_none_left(purpose, fn -> :ok end) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp remove(purpose) do
    filters = URI.encode_www_form(Jason.encode!(%{"label" => ["homelab.helper=#{purpose}"]}))

    with {:ok, left} <- Client.get("/containers/json?all=true&filters=#{filters}"),
         :ok <- remove_each(left) do
      :ok
    else
      {:error, reason} -> {:error, {:mail_helpers_not_removed, reason}}
    end
  end

  defp remove_each(left) do
    Enum.reduce_while(left, :ok, fn %{"Id" => id}, :ok ->
      case HelperContainer.remove(id) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
