defmodule Homelab.AcmeStore do
  @moduledoc """
  Certificates for tests, and the `acme.json` that Traefik would keep them in, as the
  Docker API hands a file over.
  """

  @doc "The Docker API path HIAB reads Traefik's certificates at."
  def path, do: "/containers/homelab-traefik/archive?path=%2Fletsencrypt%2Facme.json"

  @doc "A self-signed certificate with exactly `names` in it, made `since` days ago to expire in `days`."
  def certificate(names, days \\ 60, since \\ 1) do
    now = DateTime.utc_now()

    %{cert: der, key: key} =
      :public_key.pkix_test_root_cert(~c"hiab test",
        validity: {date(now, -since), date(now, days)},
        extensions: [
          {:Extension, {2, 5, 29, 17}, false,
           Enum.map(names, &{:dNSName, String.to_charlist(&1)})}
        ]
      )

    %{
      names: names,
      certificate: :public_key.pem_encode([{:Certificate, der, :not_encrypted}]),
      key: :public_key.pem_encode([key_entry(key)])
    }
  end

  defp key_entry(key), do: :public_key.pem_entry_encode(elem(key, 0), key)
  defp date(now, days), do: now |> DateTime.add(days, :day) |> DateTime.to_date() |> Date.to_erl()

  @doc "The answer to a GET of `path/0` when Traefik has `certificates`."
  def archive(certificates) do
    entries =
      for %{names: [main | sans], certificate: certificate, key: key} <- certificates do
        domain = if sans == [], do: %{main: main}, else: %{main: main, sans: sans}

        %{
          domain: domain,
          certificate: Base.encode64(certificate),
          key: Base.encode64(key),
          Store: "default"
        }
      end

    {:ok, tar("acme.json", Jason.encode!(%{letsencrypt: %{Certificates: entries}}))}
  end

  @doc "A tar of one file."
  def tar(name, contents) do
    path = Path.join(System.tmp_dir!(), "hiab-test-#{System.unique_integer([:positive])}.tar")

    try do
      :ok = :erl_tar.create(String.to_charlist(path), [{String.to_charlist(name), contents}])
      File.read!(path)
    after
      File.rm(path)
    end
  end
end
