defmodule Homelab.Networking.TlsProbeTest do
  @moduledoc """
  The probe exists because Traefik's router API has no notAfter to read, and a router
  exists even while Traefik serves its self-signed default because ACME failed.

  This reads the certificate github.com serves, over the internet, so it is tagged
  :integration and excluded by default. It is the only test of the parser against a
  certificate issued by a public authority. The certificates a browser refuses
  (self-signed, expired, wrong name) are served from loopback in
  `Homelab.Networking.TlsProbeBadCertificateTest`.
  """
  use ExUnit.Case, async: true

  alias Homelab.Networking.TlsProbe

  @moduletag :integration

  test "reads a real certificate's issuer, expiry and names" do
    assert {:ok, cert} = TlsProbe.inspect_domain("github.com")

    assert cert.status == :valid
    refute cert.self_signed?
    assert cert.covers_domain?
    assert cert.issuer != ""
    assert cert.days_remaining > 0
    assert "github.com" in cert.sans
  end
end
