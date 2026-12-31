defmodule Homelab.Stalwart.RecordsTest do
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Deployments, FakeDns, MailDaemon, Stalwart}
  alias Homelab.Deployments.ReleaseSteps.PublishMailRecords
  alias Homelab.Mocks.DnsProvider
  alias Homelab.Stalwart.{Records, Roles}

  @host "mail.example.test"

  setup :set_mox_global

  setup do
    MailDaemon.start()
    dns = MailDaemon.ready_for_mail!("example.test")

    deployment =
      insert(:deployment,
        app_template: insert(:app_template, Roles.template(:server)),
        domain: @host,
        external_id: nil
      )

    {:ok, :ok} =
      Repo.transaction(fn ->
        Roles.created!(%{server: deployment}, %{domain: "example.test", inbox: "inbox"})
      end)

    %{dns: dns, deployment: deployment}
  end

  defp publish(context), do: PublishMailRecords.run(%{}, %{deployment: context.deployment})

  test "the step publishes one MX and five SRV records", context do
    assert {:ok, %{"domain" => "example.test"}} = publish(context)

    assert FakeDns.listing(context.dns, ~w(MX SRV)) == [
             {"MX", "example.test", @host, nil},
             {"SRV", "_caldavs._tcp.example.test", @host, 443},
             {"SRV", "_carddavs._tcp.example.test", @host, 443},
             {"SRV", "_imaps._tcp.example.test", @host, 993},
             {"SRV", "_submission._tcp.example.test", @host, 587},
             {"SRV", "_submissions._tcp.example.test", @host, 465}
           ]
  end

  test "the step is refused by a record that came since the install was accepted", context do
    FakeDns.add(context.dns, %{type: "MX", name: "example.test", value: "mx.example.net"})

    assert {:error, message} = publish(context)
    assert message =~ "MX example.test → mx.example.net"
    assert [%{value: "mx.example.net"}] = FakeDns.records(context.dns)
  end

  test "one that is gone from the provider is seen, and published again", context do
    {:ok, _} = publish(context)
    FakeDns.drop(context.dns, "MX", "example.test")

    assert {:ok, records} = Records.published(Stalwart.server())
    assert for({%{type: type, name: name}, false} <- records, do: {type, name}) == [{"MX", "@"}]
    assert length(records) == 6

    assert Records.publish(Stalwart.server()) == :ok
    assert {:ok, records} = Records.published(Stalwart.server())
    assert Enum.all?(records, fn {_spec, published?} -> published? end)
    assert length(FakeDns.records(context.dns)) == 6
  end

  test "a record the provider refuses is named", context do
    stub(DnsProvider, :create_record, fn _zone, _attrs ->
      {:error, {:api_error, 403, "read only"}}
    end)

    assert {:error, message} = publish(context)
    assert message =~ "Not every DNS record was published: MX @: "
    assert message =~ "read only"
  end

  test "they go before the app does, and the app stays when the provider refuses", context do
    {:ok, _} = publish(context)
    FakeDns.refuse_deletions({:api_error, 403, "read only"})

    assert {:error, {:dns_deletion_failed, _} = reason} =
             Deployments.destroy_deployment(context.deployment)

    assert Stalwart.describe(reason) =~ "Its DNS records were not deleted."
    assert Stalwart.server()
    assert length(FakeDns.records(context.dns)) == 6
  end
end
