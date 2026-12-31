defmodule Homelab.Networking.DeploymentOwnedRecordsTest do
  @moduledoc """
  Internal records that go with a deployment, and what is at the provider for a list of them.
  """
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Homelab.Factory
  import Mox

  alias Homelab.{Deployments, FakeDns, Networking}

  setup :set_mox_global

  @mx %{type: "MX", name: "@", value: "mail.example.com", priority: 10}
  @srv %{
    type: "SRV",
    name: "_imaps._tcp",
    value: "mail.example.com",
    priority: 0,
    weight: 1,
    port: 993
  }

  setup do
    insert(:dns_zone, name: "example.com")
    %{deployment: insert(:deployment, domain: "mail.example.com", external_id: nil)}
  end

  defp publish(deployment) do
    owner = Networking.deployment_owner(deployment.id)
    assert {:ok, [_, _]} = Networking.ensure_internal_records(owner, "example.com", [@mx, @srv])
    {:ok, _} = Networking.ensure_deployment_dns_records(deployment, %{internal_ip: "192.0.2.7"})
    owner
  end

  describe "removing a deployment" do
    test "removes the internal records that go with it first", %{deployment: deployment} do
      dns = FakeDns.start()
      owner = publish(deployment)
      assert length(FakeDns.records(dns)) == 3

      assert {:ok, _} = Deployments.destroy_deployment(deployment)
      assert FakeDns.records(dns) == []
      assert Networking.remove_internal_records(owner) == :ok
    end

    test "is refused when the provider refuses, with every record still there",
         %{deployment: deployment} do
      dns = FakeDns.start()
      publish(deployment)
      before = FakeDns.listing(dns, ~w(A MX SRV))

      # The SRV record is the second one asked for.
      stub(Homelab.Mocks.DnsProvider, :delete_record, fn _zone, id ->
        case Enum.find(FakeDns.records(dns), &(&1.id == id)) do
          %{type: "SRV"} -> {:error, {:api_error, 403, "read only"}}
          _ -> Agent.update(dns, &Map.delete(&1, id))
        end
      end)

      assert {:error, {:dns_deletion_failed, [{"_imaps._tcp.example.com", reason}]}} =
               Deployments.destroy_deployment(deployment)

      assert reason =~ "read only"
      assert FakeDns.listing(dns, ~w(A MX SRV)) == before
      assert {:ok, _} = Deployments.get_deployment(deployment.id)
    end

    test "leaves the records of another deployment", %{deployment: deployment} do
      dns = FakeDns.start()
      publish(deployment)
      other = insert(:deployment, domain: nil, external_id: nil)

      assert {:ok, _} = Deployments.destroy_deployment(other)
      assert length(FakeDns.records(dns)) == 3
    end
  end

  describe "a deployment with internal_dns_only" do
    @both %{internal_ip: "192.0.2.7", public_ip: "192.0.2.7"}

    test "has no public record" do
      FakeDns.start()

      only = insert(:deployment, domain: "mail.example.com", internal_dns_only: true)
      assert {:ok, [{:ok, record}]} = Networking.ensure_deployment_dns_records(only, @both)
      assert {record.type, record.scope} == {"A", :internal}

      either = insert(:deployment, domain: "app.example.com")
      assert {:ok, results} = Networking.ensure_deployment_dns_records(either, @both)
      assert [:internal, :public] = Enum.sort(for {:ok, r} <- results, do: r.scope)
    end
  end

  describe "inspect_internal_records/3" do
    test "says which are published, and what else is at their names", %{deployment: deployment} do
      dns = FakeDns.start([%{type: "MX", name: "Example.com.", value: "mx.example.net"}])
      owner = publish(deployment)

      assert {:ok, %{published: [@mx, @srv], others: [other]}} =
               Networking.inspect_internal_records(owner, "example.com", [@mx, @srv])

      assert other.value == "mx.example.net"

      FakeDns.drop(dns, "SRV", "_imaps._tcp.example.com")

      assert {:ok, %{published: [@mx]}} =
               Networking.inspect_internal_records(owner, "example.com", [@mx, @srv])
    end

    test "counts every record as another's when nobody owns them yet", %{deployment: deployment} do
      FakeDns.start([%{type: "A", name: "example.com", value: "192.0.2.1"}])
      publish(deployment)

      assert {:ok, %{others: others}} =
               Networking.inspect_internal_records(nil, "example.com", [@mx, @srv])

      assert Enum.sort(Enum.map(others, & &1.type)) == ["MX", "SRV"]
    end

    test "says why it cannot tell" do
      stub(Homelab.Mocks.DnsProvider, :list_records, fn _ ->
        {:error, {:api_error, 503, "busy"}}
      end)

      assert {:error, {:dns_list_failed, "Mock DNS answered 503: busy"}} =
               Networking.inspect_internal_records(nil, "example.com", [@mx])

      assert {:error, {:no_dns_zone_for, "example.org"}} =
               Networking.inspect_internal_records(nil, "example.org", [@mx])
    end
  end
end
