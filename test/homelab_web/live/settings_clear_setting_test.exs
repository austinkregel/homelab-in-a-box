defmodule HomelabWeb.SettingsClearSettingTest do
  @moduledoc """
  `clear_setting` removes the stored credentials the DNS section offers a Clear button
  for, and nothing else. It used to delete whatever key the event named, so a crafted
  event could remove the base domain, which the next boot refuses to start without.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Settings
  alias HomelabWeb.SettingsLive.DnsSection

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{conn: conn} do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    Settings.set("base_domain", "lab.example.com")
    Settings.set("cloudflare_api_token", "cf-token", encrypt: true)
    Settings.set("acme_dns_api_token", "acme-token", encrypt: true)

    on_exit(fn ->
      Enum.each(~w(base_domain cloudflare_api_token acme_dns_api_token), &Settings.evict/1)
    end)

    {:ok, view, _html} = live(conn, ~p"/settings")
    render_click(view, "switch_section", %{"section" => "dns"})
    %{view: view}
  end

  test "a key with no Clear button is refused and kept", %{view: view} do
    render_click(view, "clear_setting", %{"key" => "base_domain"})

    assert Settings.get("base_domain") == "lab.example.com"
    assert has_element?(view, "#flash-error", "base_domain")
  end

  test "each Clear button removes its credential", %{view: view} do
    view |> element("#clear-cloudflare-api-token") |> render_click()
    assert Settings.get("cloudflare_api_token") == nil

    view |> element("#clear-acme-dns-api-token") |> render_click()
    assert Settings.get("acme_dns_api_token") == nil
  end

  test "the keys the section offers to clear are the keys clear_setting accepts", %{
    view: view
  } do
    offered =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([phx-click="clear_setting"]))
      |> LazyHTML.attribute("phx-value-key")
      |> MapSet.new()

    assert offered == MapSet.new(DnsSection.clearable_settings())
  end
end
