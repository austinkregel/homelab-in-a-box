defmodule Homelab.Infrastructure.AcmeCertificates do
  @moduledoc """
  The certificates Traefik ordered and keeps in its `acme.json`, with their private keys.

  Nothing here is logged, and no error carries what was read.
  """

  alias Homelab.{Config, Infrastructure}
  alias Homelab.Networking.TlsProbe

  @type t :: %{
          names: [String.t()],
          certificate: String.t(),
          key: String.t(),
          not_before: DateTime.t(),
          not_after: DateTime.t()
        }

  @doc """
  Every certificate, with the names in it, the PEM chain, the PEM key, and the times it is valid
  between. None when there is no Traefik, or it has ordered none.
  """
  @spec list() :: {:ok, [t()]} | {:error, term()}
  def list do
    case Infrastructure.acme_store() do
      {:ok, %{"letsencrypt" => %{"Certificates" => [_ | _] = entries}}} -> decode_all(entries)
      {:ok, _none} -> {:ok, []}
      {:error, {:acme_account_unparseable, _reason}} -> {:error, :acme_store_unparseable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_all(entries) do
    decoded = Enum.map(entries, &decode/1)
    if :error in decoded, do: {:error, :acme_store_unparseable}, else: {:ok, decoded}
  end

  defp decode(%{"certificate" => certificate, "key" => key}) do
    with {:ok, certificate} <- Base.decode64(certificate),
         {:ok, key} <- Base.decode64(key),
         [{:Certificate, der, :not_encrypted} | _] <- :public_key.pem_decode(certificate) do
      %{sans: sans, subject: subject} = described = TlsProbe.describe(der, "")
      names = if sans == [], do: [subject], else: sans

      %{
        names: names |> Enum.map(&String.downcase/1) |> Enum.uniq(),
        certificate: certificate,
        key: key,
        not_before: described.not_before,
        not_after: described.not_after
      }
    else
      _ -> :error
    end
  end

  defp decode(_entry), do: :error

  @doc """
  The certificate among `certificates` whose only name is `host`, the one that expires last
  when there are several, or nil.
  """
  @spec only_for([t()], String.t()) :: t() | nil
  def only_for(certificates, host) do
    certificates
    |> Enum.filter(&(&1.names == [String.downcase(host)]))
    |> Enum.max_by(& &1.not_after, DateTime, fn -> nil end)
  end

  @doc """
  The name in one of `certificates` that covers `host`, in a certificate that has other names
  or is a wildcard, or nil. Traefik orders nothing for a host that has one.
  """
  @spec shared_name([t()], String.t()) :: String.t() | nil
  def shared_name(certificates, host) do
    host = String.downcase(host)

    for(%{names: names} <- certificates, names != [host], name <- names, do: name)
    |> Enum.find(&covers?(&1, host))
  end

  defp covers?("*." <> parent, host),
    do: host != parent and Config.under_wildcard?(host, parent)

  defp covers?(name, host), do: name == host
end
