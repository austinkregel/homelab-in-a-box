defmodule Homelab.Infrastructure.AcmeCertificatesTest do
  use ExUnit.Case, async: true

  import Mox

  alias Homelab.AcmeStore
  alias Homelab.Infrastructure.AcmeCertificates

  setup :verify_on_exit!

  @host "mail.example.test"

  setup do
    Process.put(:docker_client, Homelab.Mocks.DockerClient)
    :ok
  end

  defp traefik_holds(answer) do
    path = AcmeStore.path()
    expect(Homelab.Mocks.DockerClient, :get, fn ^path, _opts -> answer end)
  end

  defp list!(certificates) do
    traefik_holds(AcmeStore.archive(certificates))
    assert {:ok, listed} = AcmeCertificates.list()
    listed
  end

  test "reads each certificate with its names, chain, key and expiry" do
    own = AcmeStore.certificate([@host], 60)
    wildcard = AcmeStore.certificate(["example.org", "*.example.org"])

    assert [read, %{names: ["example.org", "*.example.org"]}] = list!([own, wildcard])
    assert read.names == [@host]
    assert read.certificate == own.certificate
    assert read.key == own.key
    assert DateTime.diff(read.not_after, DateTime.utc_now(), :day) in 58..60
  end

  test "has none without a Traefik, or before it ordered one" do
    traefik_holds({:error, {:not_found, "No such container"}})
    assert AcmeCertificates.list() == {:ok, []}

    traefik_holds({:ok, AcmeStore.tar("acme.json", "")})
    assert AcmeCertificates.list() == {:ok, []}

    traefik_holds(
      {:ok, AcmeStore.tar("acme.json", ~s({"letsencrypt":{"Account":{},"Certificates":null}}))}
    )

    assert AcmeCertificates.list() == {:ok, []}
  end

  test "an error does not carry what is in the file" do
    for contents <- [
          ~s({"letsencrypt": {"key": "private),
          ~s(["private"]),
          ~s({"letsencrypt":{"Certificates":[{"certificate":"private","key":"private"}]}})
        ] do
      traefik_holds({:ok, AcmeStore.tar("acme.json", contents)})
      assert AcmeCertificates.list() == {:error, :acme_store_unparseable}
    end

    traefik_holds({:error, :econnrefused})
    assert AcmeCertificates.list() == {:error, {:acme_account_unreadable, :econnrefused}}
  end

  describe "only_for/2" do
    test "is the certificate whose only name is the host" do
      certificates =
        list!([
          AcmeStore.certificate([@host, "example.test"]),
          AcmeStore.certificate(["*.example.test"]),
          AcmeStore.certificate(["other.example.test"])
        ])

      assert AcmeCertificates.only_for(certificates, @host) == nil

      [own] = list!([AcmeStore.certificate([@host])])
      assert AcmeCertificates.only_for([own | certificates], @host) == own
      assert AcmeCertificates.only_for([own], "MAIL.example.test") == own
    end

    test "goes by the names in the certificate, not by what the file calls it" do
      both = AcmeStore.certificate([@host, "example.test"])
      listed = list!([%{both | names: [@host]}])

      assert AcmeCertificates.only_for(listed, @host) == nil
    end

    test "is the one that expires last" do
      certificates =
        list!([AcmeStore.certificate([@host], 80), AcmeStore.certificate([@host], 10)])

      assert AcmeCertificates.only_for(certificates, @host) == hd(certificates)
    end
  end

  test "shared_name/2 names what else covers the host" do
    for {names, shared} <- [
          {[@host], nil},
          {["example.test", "*.example.test"], "*.example.test"},
          {["example.test", @host], @host},
          {["*.test"], nil},
          {["*.mail.example.test"], nil},
          {["mail.example.org"], nil}
        ] do
      assert {names, AcmeCertificates.shared_name(list!([AcmeStore.certificate(names)]), @host)} ==
               {names, shared}
    end
  end
end
