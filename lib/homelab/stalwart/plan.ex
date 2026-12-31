defmodule Homelab.Stalwart.Plan do
  @moduledoc """
  The settings Stalwart is given before its first start, as the operations that
  `stalwart-cli apply` reads: one JSON object per line.

  They keep mail inside the network. A recipient at any other domain is refused, the spam
  filter and the checks of a sender are off because they look the sender up on the internet,
  mail that Stalwart makes itself, such as an away reply, has no way out, it downloads nothing,
  and no account can have it send notices of new mail elsewhere. Its DNS server is its own
  loopback address, where there is none.
  """

  alias Homelab.Stalwart.{Roles, Server}

  # The checks that ask the DNS of the sender's domain.
  @sender_checks ~w(arcVerify dkimVerify dmarcVerify reverseIpVerify spfEhloVerify spfFromVerify)

  # The roles it comes with, by which it knows what an account may do.
  @roles ["User", "Group", "Tenant Administrator", "System Administrator"]
  @push ~w(jmapPushSubscriptionCreate jmapPushSubscriptionUpdate)

  # What it blocks an address for: refused recipients, wrong passwords, connections that are
  # kept open, and requests for pages that only a scan asks for.
  @blocks ~w(abuseBanPeriod authBanPeriod loiterBanPeriod scanBanPeriod)

  # What `Homelab.Stalwart.Accounts`, `Homelab.Stalwart.Certificate` and
  # `Homelab.Stalwart.Exemptions` need.
  @api_permissions ~w(authenticate
    sysDomainGet sysDomainQuery sysDomainUpdate sysAccountGet sysAccountQuery
    sysCertificateGet sysCertificateQuery sysCertificateCreate sysCertificateUpdate
    sysSystemSettingsGet sysSystemSettingsUpdate
    sysAllowedIpGet sysAllowedIpQuery sysAllowedIpCreate sysAllowedIpUpdate sysAllowedIpDestroy
    sysActionCreate actionReloadSettings)

  # What HIAB's exemptions are known by. The web admin shows it beside each.
  @exemption_reason "HIAB: an address that apps on this machine share"

  @doc """
  Everything but the certificate. `passwords` are those of the inbox and of the
  administrator, by account, and `web_admin` is the path of the web admin's archive.
  """
  @spec build(Server.t(), String.t(), %{String.t() => String.t()}, String.t()) :: String.t()
  def build(%Server{} = server, host, passwords, web_admin) do
    encode([
      upsert("Domain", "name", %{
        "domain" => %{
          "name" => server.domain,
          "enable" => true,
          "catchAllAddress" => Server.address(server, server.inbox),
          "certificateManagement" => %{"@type" => "Manual"},
          "dkimManagement" => %{"@type" => "Manual"},
          "dnsManagement" => %{"@type" => "Manual"}
        }
      }),
      update("SystemSettings", %{"defaultHostname" => host, "defaultDomainId" => "#domain"}),
      # It downloads the rules whether or not the filter is on.
      update("SpamSettings", %{"enable" => false, "spamFilterRulesUrl" => nil}),
      update("SenderAuth", Map.new(@sender_checks, &{&1, always("disable")})),
      # It asks a DNS server something at every start, and needs no answer of one.
      update("DnsResolver", %{
        "@type" => "Custom",
        "servers" => %{"0" => %{"address" => "127.0.0.1", "port" => 53, "protocol" => "udp"}}
      }),
      update("MtaStageRcpt", %{"allowRelaying" => always("false")}),
      update("MtaOutboundStrategy", %{"route" => always("'local'")}),
      # Traefik says who the client is. A container on a network of Stalwart's can ask this port
      # too, and say what it likes, so it can have another address blocked.
      update("Http", %{"clientIpSource" => "xForwardedFor", "forwardedHops" => 1}),
      # An hour, in milliseconds. A block has no end otherwise.
      update("Security", Map.new(@blocks, &{&1, 3_600_000})),
      upsert("NetworkListener", "name", listeners()),
      upsert("Account", "name", %{
        "inbox" => account(server.inbox, passwords),
        "admin" => Map.put(account(Server.admin(), passwords), "roles", %{"@type" => "Admin"})
      }),
      upsert("Application", "description", %{
        "web" => %{
          "description" => "Stalwart Web Interface",
          "resourceUrl" => "file://#{web_admin}"
        }
      }),
      create("Tracer", %{
        "log" => %{"@type" => "Stdout", "enable" => true, "level" => "info"}
      })
    ])
  end

  @doc """
  What is given to it once it has started without its recovery mode. That start migrates the
  settings, which sets `Asn` back to downloading where the world's addresses are from GitHub.
  """
  @spec after_migration() :: String.t()
  def after_migration do
    encode([
      update("Asn", %{"@type" => "Disabled"}),
      # A mail app can ask to be told of new mail at any address on the internet.
      upsert(
        "Role",
        "description",
        Map.new(@roles, fn role ->
          {role, %{"description" => role, "disabledPermissions" => Map.new(@push, &{&1, true})}}
        end)
      )
    ])
  end

  @doc """
  The key HIAB signs in with. It can do what HIAB does with it and no more: read no mail, and
  change no account.
  """
  @spec api_key() :: String.t()
  def api_key do
    Jason.encode!(%{
      "description" => "HIAB",
      "permissions" => %{
        "@type" => "Replace",
        "permissions" => Map.new(@api_permissions, &{&1, true})
      }
    })
  end

  @doc "Has Stalwart read its certificate from its two files, and call itself by the name in it."
  @spec certificate(String.t(), cert :: String.t(), key :: String.t()) :: String.t()
  def certificate(host, cert, key) do
    encode([
      upsert("Certificate", "certificate", %{
        "mail" => %{"certificate" => file(cert), "privateKey" => file(key)}
      }),
      update("SystemSettings", %{"defaultHostname" => host})
    ])
  end

  @doc """
  Has Stalwart never block `addresses`, and no others of `exemption_reason/0`. It takes effect
  with `reload/0`, which has to be a plan of its own: one plan removes last.
  """
  @spec exemptions([String.t()]) :: String.t()
  def exemptions(addresses) do
    encode([
      %{
        "@type" => "reconcile",
        "object" => "AllowedIp",
        "matchOn" => ["address"],
        "scope" => %{"reason" => @exemption_reason},
        "value" => Map.new(addresses, &{&1, %{"address" => &1, "reason" => @exemption_reason}})
      }
    ])
  end

  @doc "What HIAB's exemptions say they are for, which tells them from the operator's."
  @spec exemption_reason() :: String.t()
  def exemption_reason, do: @exemption_reason

  @doc "Has Stalwart read its settings again."
  @spec reload() :: String.t()
  def reload, do: encode([create("Action", %{"reload" => %{"@type" => "ReloadSettings"}})])

  @doc "Makes `address` the one that gets the mail no account does."
  @spec catch_all(Server.t(), String.t()) :: String.t()
  def catch_all(%Server{domain: domain}, address) do
    encode([
      upsert("Domain", "name", %{
        "domain" => %{"name" => domain, "catchAllAddress" => address}
      })
    ])
  end

  defp listeners do
    mail =
      for {port, name, _label} <- Roles.mail_ports(), into: %{} do
        protocol = if name == "imaps", do: "imap", else: "smtp"
        {name, listener(name, protocol, port, true, name in ["submissions", "imaps"])}
      end

    Map.put(mail, "http", listener("http", "http", Roles.http_port(), false, false))
  end

  defp listener(name, protocol, port, tls?, implicit?) do
    %{
      "name" => name,
      "protocol" => protocol,
      "bind" => %{"[::]:#{port}" => true},
      "useTls" => tls?,
      "implicitTls" => implicit?
    }
  end

  defp account(name, passwords) do
    %{
      "@type" => "User",
      "name" => name,
      "domainId" => "#domain",
      "credentials" => %{
        "0" => %{"@type" => "Password", "secret" => Map.fetch!(passwords, name)}
      }
    }
  end

  defp file(path), do: %{"@type" => "File", "filePath" => path}
  defp always(value), do: %{"match" => %{}, "else" => value}

  defp update(object, value), do: %{"@type" => "update", "object" => object, "value" => value}
  defp create(object, value), do: %{"@type" => "create", "object" => object, "value" => value}

  defp upsert(object, key, value),
    do: %{"@type" => "upsert", "object" => object, "matchOn" => [key], "value" => value}

  defp encode(operations), do: Enum.map_join(operations, "\n", &Jason.encode!/1)
end
