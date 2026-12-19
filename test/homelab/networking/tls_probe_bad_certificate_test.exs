defmodule Homelab.Networking.TlsProbeBadCertificateTest do
  @moduledoc """
  The certificates a browser refuses (self-signed, expired, issued for another name) and
  what the probe says about each.

  Each test starts a TLS server on loopback and serves it a certificate made by OTP's own
  generator (`:public_key.pkix_test_data/1`, `:public_key.pkix_test_root_cert/2`), so
  these run everywhere and need no internet. `TlsProbeTest` reads a certificate issued by
  a public authority.
  """
  use ExUnit.Case, async: true

  alias Homelab.Networking.TlsProbe

  @subject_alt_name {2, 5, 29, 17}

  # The headline case: Traefik serves this shape when ACME never issued for a custom
  # domain. The certificate is in date and names the host, so being self-signed is the
  # only thing wrong with it.
  test "flags a self-signed certificate" do
    port = serve!(self_signed(sans: ["localhost"], expires_on: days_from_today(60)))

    assert {:ok, cert} = TlsProbe.inspect_domain("localhost", port: port)

    assert cert.status == :self_signed
    assert cert.self_signed?
    assert cert.issuer == cert.subject
    assert cert.covers_domain?
    assert cert.days_remaining > 0
  end

  test "flags an expired certificate with a negative day count" do
    expired_on = days_from_today(-30)
    port = serve!(issued(sans: ["localhost"], expires_on: expired_on))

    assert {:ok, cert} = TlsProbe.inspect_domain("localhost", port: port)

    assert cert.status == :expired
    assert DateTime.to_date(cert.not_after) == expired_on
    # Whole days, so 29 or 30 by the time of day.
    assert cert.days_remaining in [-30, -29]
    refute cert.self_signed?
    assert cert.covers_domain?
  end

  describe "a certificate served for a different name" do
    test "is flagged" do
      port = serve!(issued(sans: ["other.example.test"], expires_on: days_from_today(60)))

      assert {:ok, cert} = TlsProbe.inspect_domain("localhost", port: port)

      assert cert.status == :name_mismatch
      refute cert.covers_domain?
      assert cert.matched_name == nil
      assert cert.sans == ["other.example.test"]
    end

    # A wildcard covers one label, so `*.0.1` does not cover `127.0.0.1`, which is two
    # labels below `0.1`. The loopback address stands in for a multi-label host name: it is
    # the only one that reaches this server without the host's resolver.
    test "is flagged when a wildcard names a parent further up" do
      port = serve!(issued(sans: ["*.0.1"], expires_on: days_from_today(60)))

      assert {:ok, cert} = TlsProbe.inspect_domain("127.0.0.1", port: port)

      assert cert.status == :name_mismatch
      refute cert.covers_domain?
      assert cert.sans == ["*.0.1"]
    end
  end

  defp days_from_today(days), do: Date.add(Date.utc_today(), days)

  # A certificate issued by an authority of its own, as `:ssl.listen/2` options.
  defp issued(opts) do
    %{root: certificate_options(opts), peer: certificate_options(opts)}
    |> :public_key.pkix_test_data()
    |> Keyword.take([:cert, :key])
  end

  defp self_signed(opts) do
    %{cert: cert, key: key} =
      :public_key.pkix_test_root_cert(~c"localhost", certificate_options(opts))

    [cert: cert, key: {:ECPrivateKey, :public_key.der_encode(:ECPrivateKey, key)}]
  end

  defp certificate_options(opts) do
    expires_on = Keyword.fetch!(opts, :expires_on)
    names = for name <- Keyword.fetch!(opts, :sans), do: {:dNSName, String.to_charlist(name)}

    [
      key: {:namedCurve, :secp256r1},
      digest: :sha256,
      validity: {Date.to_erl(Date.add(expires_on, -90)), Date.to_erl(expires_on)},
      extensions: [{:Extension, @subject_alt_name, false, names}]
    ]
  end

  # Serves one connection, which is all the probe opens, and returns the port the OS
  # chose. The listener belongs to the server process and closes with it.
  defp serve!(certificate) do
    test = self()

    start_supervised!({Task,
     fn ->
       {:ok, listener} = :ssl.listen(0, [ip: {127, 0, 0, 1}, active: false] ++ certificate)
       {:ok, {_ip, port}} = :ssl.sockname(listener)
       send(test, {:listening, port})

       {:ok, transport} = :ssl.transport_accept(listener)
       {:ok, socket} = :ssl.handshake(transport)
       # Held open until the probe has read the certificate and hung up.
       {:error, :closed} = :ssl.recv(socket, 0)
     end})

    assert_receive {:listening, port}, 5_000
    port
  end
end
