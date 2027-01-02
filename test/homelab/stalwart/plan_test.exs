defmodule Homelab.Stalwart.PlanTest do
  use ExUnit.Case, async: true

  alias Homelab.Stalwart.{Plan, Server}

  @server %Server{domain: "example.test", inbox: "post"}

  setup_all do
    plan =
      Plan.build(
        @server,
        "mail.example.test",
        %{"post" => "for-the-inbox", "admin" => "for-the-admin"},
        "/etc/stalwart/web-admin.zip"
      )

    %{operations: decode(plan)}
  end

  defp decode(plan), do: for(line <- String.split(plan, "\n"), do: Jason.decode!(line))

  defp value(operations, object) do
    assert [%{"value" => value}] = Enum.filter(operations, &(&1["object"] == object))
    value
  end

  test "takes mail for the one domain, and the inbox gets what no account does", context do
    assert %{"domain" => domain} = value(context.operations, "Domain")
    assert %{"name" => "example.test", "catchAllAddress" => "post@example.test"} = domain

    assert %{"defaultHostname" => "mail.example.test", "defaultDomainId" => "#domain"} =
             value(context.operations, "SystemSettings")
  end

  test "lets no mail out, and looks nobody up", context do
    never = %{"match" => %{}, "else" => "false"}
    assert value(context.operations, "MtaStageRcpt") == %{"allowRelaying" => never}

    assert value(context.operations, "MtaOutboundStrategy") ==
             %{"route" => %{"match" => %{}, "else" => "'local'"}}

    assert value(context.operations, "SpamSettings") ==
             %{"enable" => false, "spamFilterRulesUrl" => nil}

    assert value(decode(Plan.after_migration()), "Asn") == %{"@type" => "Disabled"}

    assert %{"@type" => "Custom", "servers" => servers} = value(context.operations, "DnsResolver")
    assert [%{"address" => "127.0.0.1"}] = Map.values(servers)

    checks = value(context.operations, "SenderAuth")
    assert map_size(checks) == 6
    for {check, rule} <- checks, do: assert({check, rule["else"]} == {check, "disable"})
  end

  test "has no account send notices elsewhere, whatever its role", _context do
    roles = value(decode(Plan.after_migration()), "Role")

    assert Enum.sort(Map.keys(roles)) ==
             ["Group", "System Administrator", "Tenant Administrator", "User"]

    for {name, role} <- roles do
      assert role["description"] == name

      assert role["disabledPermissions"] ==
               %{"jmapPushSubscriptionCreate" => true, "jmapPushSubscriptionUpdate" => true}
    end
  end

  test "blocks an address for an hour and no longer", context do
    assert Enum.sort(value(context.operations, "Security")) ==
             for(
               kind <- ~w(abuseBanPeriod authBanPeriod loiterBanPeriod scanBanPeriod),
               do: {kind, 3_600_000}
             )
  end

  test "makes the inbox and one administrator", context do
    accounts = value(context.operations, "Account")

    assert Enum.sort(for {_, a} <- accounts, do: {a["name"], a["roles"], secret(a)}) == [
             {"admin", %{"@type" => "Admin"}, "for-the-admin"},
             {"post", nil, "for-the-inbox"}
           ]
  end

  defp secret(%{"credentials" => %{"0" => %{"secret" => secret}}}), do: secret

  test "listens on the four mail ports with TLS, and for Traefik without", context do
    listeners = context.operations |> value("NetworkListener") |> Map.values()

    assert Enum.sort(
             for l <- listeners,
                 do: {Map.keys(l["bind"]), l["protocol"], l["useTls"], l["implicitTls"]}
           ) == [
             {["[::]:25"], "smtp", true, false},
             {["[::]:465"], "smtp", true, true},
             {["[::]:587"], "smtp", true, false},
             {["[::]:8080"], "http", false, false},
             {["[::]:993"], "imap", true, true}
           ]
  end

  test "has the web admin from the file HIAB put there", context do
    assert %{"web" => %{"resourceUrl" => "file:///etc/stalwart/web-admin.zip"}} =
             value(context.operations, "Application")
  end
end
