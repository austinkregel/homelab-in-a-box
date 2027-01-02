defmodule Homelab.Catalogs.CuratedTest do
  use ExUnit.Case, async: true

  alias Homelab.Catalog.EnvSchema
  alias Homelab.Catalogs.Curated

  setup do
    :persistent_term.erase({Curated, :entries})
    :ok
  end

  describe "driver metadata" do
    test "returns driver_id" do
      assert Curated.driver_id() == "curated"
    end

    test "returns display_name" do
      assert Curated.display_name() == "Curated"
    end

    test "returns description" do
      assert is_binary(Curated.description())
    end
  end

  describe "browse/1" do
    test "returns a list of catalog entries" do
      assert {:ok, entries} = Curated.browse()
      assert is_list(entries)
      assert length(entries) > 0
    end

    test "entries have required fields" do
      {:ok, [entry | _]} = Curated.browse()
      assert entry.name != nil
      assert entry.source == "curated"
    end
  end

  describe "search/2" do
    test "finds entries matching query" do
      {:ok, all} = Curated.browse()
      first_name = hd(all).name

      {:ok, results} = Curated.search(first_name)
      assert length(results) > 0

      assert Enum.any?(results, fn e ->
               String.contains?(String.downcase(e.name), String.downcase(first_name))
             end)
    end

    test "returns empty list for no matches" do
      {:ok, results} = Curated.search("zzz_nonexistent_app_zzz")
      assert results == []
    end
  end

  describe "app_details/1" do
    test "returns entry by name" do
      {:ok, [entry | _]} = Curated.browse()
      assert {:ok, detail} = Curated.app_details(entry.name)
      assert detail.name == entry.name
    end

    test "returns error for unknown app" do
      assert {:error, :not_found} = Curated.app_details("nonexistent_app")
    end
  end

  # RustFS falls back to a published default key when it is given none.
  describe "object storage" do
    test "RustFS asks for both of its keys and suggests no value for either" do
      assert {:ok, entry} = Curated.app_details("RustFS")

      assert Enum.sort(entry.required_env) == ["RUSTFS_ACCESS_KEY", "RUSTFS_SECRET_KEY"]
      assert entry.default_env == %{"RUSTFS_ACCESS_KEY" => "", "RUSTFS_SECRET_KEY" => ""}
    end

    # Port 9001 serves the web page and the storage API it calls, so one address is enough.
    test "RustFS answers at the port that serves its web page" do
      assert {:ok, entry} = Curated.app_details("RustFS")

      assert [%{"internal" => 9001}] = Enum.filter(entry.required_ports, &(&1["role"] == "web"))
    end
  end

  # The catalog listed Gluetun long before anything could express what it needs, so it
  # was offered as deployable and could never open a tunnel: no NET_ADMIN, no
  # /dev/net/tun, no src_valid_mark. A VPN client without those is not degraded, it is
  # broken — and it fails from inside itself, so it reads as an app bug.
  describe "kernel privileges" do
    test "Gluetun carries everything it needs to actually work" do
      assert {:ok, entry} = Curated.app_details("Gluetun")

      assert entry.capabilities_add == ["NET_ADMIN"]

      assert entry.devices == [
               %{
                 "host_path" => "/dev/net/tun",
                 "container_path" => "/dev/net/tun",
                 "permissions" => "rwm"
               }
             ]

      # WireGuard's packets are dropped by reverse-path filtering without this.
      assert entry.sysctls == %{"net.ipv4.conf.all.src_valid_mark" => "1"}

      # And the key without which it cannot connect under any protocol is marked
      # required, so the wizard asks for it rather than deploying something that fails.
      assert "VPN_SERVICE_PROVIDER" in entry.required_env
    end

    # Gluetun speaks WireGuard or OpenVPN, never both, and each needs its own credentials.
    test "Gluetun asks for the credentials of the protocol in use and not the other one" do
      assert {:ok, entry} = Curated.app_details("Gluetun")

      wireguard = EnvSchema.required_keys(entry.env_schema, %{"VPN_TYPE" => "wireguard"})
      openvpn = EnvSchema.required_keys(entry.env_schema, %{"VPN_TYPE" => "openvpn"})

      assert "WIREGUARD_PRIVATE_KEY" in wireguard
      assert "WIREGUARD_ADDRESSES" in wireguard
      refute "OPENVPN_USER" in wireguard

      assert "OPENVPN_USER" in openvpn
      assert "OPENVPN_PASSWORD" in openvpn
      refute "WIREGUARD_PRIVATE_KEY" in openvpn

      # Neither protocol's credentials belong in the flat list, which cannot express
      # the choice.
      refute "WIREGUARD_PRIVATE_KEY" in entry.required_env
      refute "OPENVPN_USER" in entry.required_env
    end

    test "Gluetun offers its protocol as a choice rather than free text, and marks its secrets" do
      assert {:ok, entry} = Curated.app_details("Gluetun")

      assert EnvSchema.enum(entry.env_schema, "VPN_TYPE") == ["wireguard", "openvpn"]
      assert EnvSchema.secret?(entry.env_schema, "WIREGUARD_PRIVATE_KEY")
      assert EnvSchema.secret?(entry.env_schema, "OPENVPN_PASSWORD")
      refute EnvSchema.secret?(entry.env_schema, "VPN_TYPE")
    end

    test "the OpenVPN branch can carry a custom config" do
      assert {:ok, entry} = Curated.app_details("Gluetun")

      assert Map.has_key?(entry.default_env, "OPENVPN_CUSTOM_CONFIG")
      assert Map.has_key?(entry.env_schema, "OPENVPN_CUSTOM_CONFIG")
    end

    test "Gluetun is declared as a network donor, which is what derives its firewall rules" do
      assert {:ok, entry} = Curated.app_details("Gluetun")
      assert entry.netns_donor_kind == "gluetun"
    end

    test "a catalog volume can nominate a host folder rather than a managed volume" do
      # Without type/source every catalog app defaulted to a managed volume — correct for
      # an app's own state, wrong for the class of app whose point is reading data the
      # operator already has. The catalog could not express the difference at all.
      assert {:ok, entry} = Curated.app_details("Gitea")

      assert Enum.all?(entry.required_volumes, &Map.has_key?(&1, "type"))
      assert Enum.all?(entry.required_volumes, &(&1["type"] == "volume"))
    end

    test "an ordinary app declares none of it" do
      assert {:ok, entry} = Curated.app_details("Gitea")

      assert entry.capabilities_add == []
      assert entry.devices == []
      assert entry.sysctls == %{}
      assert entry.netns_donor_kind == nil
      assert entry.env_schema == %{}
    end
  end
end
