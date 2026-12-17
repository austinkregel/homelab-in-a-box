defmodule HomelabWeb.SetupBaseDomainTest do
  # Setup step 1 stores the base domain as a hostname, or not at all.
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Settings

  setup :set_mox_global

  setup do
    Settings.set("setup_completed", "false")
    Settings.set("base_domain", "before.example.test")

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:description, fn -> "Docker Engine orchestrator" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)
    |> stub(:description, fn -> "Traefik reverse proxy" end)

    on_exit(fn -> Enum.each(~w(instance_name base_domain), &Settings.evict/1) end)

    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  for value <- ["/", "https://", " ", "lab"] do
    test "#{inspect(value)} keeps the wizard on step 1 with an error on the field", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/setup")

      view
      |> form("#step1-form", %{
        "step1" => %{"instance_name" => "Lab", "base_domain" => unquote(value)}
      })
      |> render_submit()

      assert Settings.get("base_domain") == "before.example.test"
      assert has_element?(view, "#step1_base_domain[aria-invalid=true]")
      assert has_element?(view, "#step1-form", "at least two labels")
    end
  end

  test "a pasted URL is saved as its hostname and the wizard moves on", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/setup")

    view
    |> form("#step1-form", %{
      "step1" => %{"instance_name" => "Lab", "base_domain" => "https://Lab.Example.com/"}
    })
    |> render_submit()

    assert_patch(view, ~p"/setup?step=2")
    assert Settings.get("base_domain") == "lab.example.com"
  end
end
