defmodule HomelabWeb.DashboardTrafficRoutesTest do
  @moduledoc """
  The Dashboard's Traffic rows find a deployment's counters the way its Traffic tab does:
  by every router the deployment's labels define, matched to Traefik's provider-qualified
  names exactly, and summed.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    :ok
  end

  @metrics %{
    cpu_percent: 10.0,
    memory_percent: 20.0,
    memory_used: 1_000_000,
    memory_total: 5_000_000,
    docker: %{"Containers" => 2, "ContainersRunning" => 2}
  }

  defp stats(requests, errors \\ 0) do
    %{
      requests_total: requests,
      requests_bytes_total: 0,
      responses_bytes_total: 0,
      error_count: errors
    }
  end

  defp app(tenant, name, domain, overrides \\ []) do
    insert(
      :deployment,
      [
        tenant: tenant,
        app_template: insert(:app_template, name: name, exposure_mode: :public),
        status: :running,
        domain: domain
      ] ++ overrides
    )
  end

  defp text(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp render_traffic(conn, traefik) do
    {:ok, view, _html} = live(conn, ~p"/")
    send(view.pid, {:metrics, Map.put(@metrics, :traefik, traefik)})
    _ = :sys.get_state(view.pid)
    {view, render(view)}
  end

  test "an app whose domain is inside another app's domain shows only its own traffic", %{
    conn: conn
  } do
    tenant = insert(:tenant)
    shop = app(tenant, "shop", "shop.example.test")
    myshop = app(tenant, "myshop", "myshop.example.test")

    {_view, html} =
      render_traffic(conn, %{
        "myshop-example-test@docker" => stats(500),
        "shop-example-test@docker" => stats(7)
      })

    assert text(html, "#dashboard-traffic-#{shop.id} td:nth-child(2)") == "7"
    assert text(html, "#dashboard-traffic-#{myshop.id} td:nth-child(2)") == "500"
  end

  test "an app Traefik has not counted gets no row, not a neighbour's traffic", %{conn: conn} do
    tenant = insert(:tenant)
    shop = app(tenant, "shop", "shop.example.test")
    myshop = app(tenant, "myshop", "myshop.example.test")

    {view, _html} = render_traffic(conn, %{"myshop-example-test@docker" => stats(500)})

    refute has_element?(view, "#dashboard-traffic-#{shop.id}")
    assert has_element?(view, "#dashboard-traffic-#{myshop.id}")
  end

  test "an app's row sums every route its labels define", %{conn: conn} do
    tenant = insert(:tenant)

    shop =
      app(tenant, "shop", "shop.example.test",
        additional_domains: [%{"host" => "store.example.test"}]
      )

    {_view, html} =
      render_traffic(conn, %{
        "shop-example-test@docker" => stats(7, 1),
        "store-example-test@docker" => stats(3, 2)
      })

    assert text(html, "#dashboard-traffic-#{shop.id} td:nth-child(2)") == "10"
    assert text(html, "#dashboard-traffic-#{shop.id} td:nth-child(5)") == "3"
  end
end
