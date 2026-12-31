defmodule Homelab.Release.MalformedDnsKeys do
  @moduledoc """
  Finds UniFi records named `app.<Cloudflare zone id>` where `app.<zone name>` was meant.

  Earlier versions gave the UniFi driver the zone's Cloudflare id as if it were its name, so a
  zone that Cloudflare also holds got records nothing resolves. They are listed for the
  operator to delete in UniFi, and never deleted from here.

      bin/homelab rpc 'IO.inspect(Homelab.Release.MalformedDnsKeys.list(), limit: :infinity)'
  """

  import Ecto.Query

  alias Homelab.DnsProviders.Unifi
  alias Homelab.Networking.{DnsZone, ProviderError}
  alias Homelab.Repo

  @type found :: %{name: String.t(), type: String.t(), value: String.t(), id: String.t()}

  @doc """
  The malformed records of every zone, read from UniFi with the settings HIAB has. Nothing is
  written. A list UniFi does not give is an error, so an empty list means there are none.
  """
  @spec list() :: {:ok, [found()]} | {:error, String.t()}
  def list do
    from(z in DnsZone,
      where: not is_nil(z.provider_zone_id) and z.provider_zone_id != "",
      order_by: z.name
    )
    |> Repo.all()
    |> Enum.reduce_while({:ok, []}, fn zone, {:ok, found} ->
      # The driver lists by the ending of the name, which is the id here.
      case Unifi.list_records(%DnsZone{name: zone.provider_zone_id}) do
        {:ok, records} ->
          {:cont, {:ok, found ++ Enum.map(records, &Map.take(&1, [:name, :type, :value, :id]))}}

        {:error, reason} ->
          {:halt, {:error, ProviderError.sentence(Unifi, reason)}}
      end
    end)
  end
end
