defmodule HomelabWeb.CatalogDeployAccessTest do
  @moduledoc """
  The catalog's deploy dialog opens on the template's own access, as the wizard does.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  setup :set_mox_global

  setup do
    previous = Application.get_env(:homelab, :application_catalogs)
    Application.put_env(:homelab, :application_catalogs, [])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:homelab, :application_catalogs, previous),
        else: Application.delete_env(:homelab, :application_catalogs)
    end)

    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    :ok
  end

  for mode <- ~w(sso_protected public private)a do
    test "a #{mode} template's dialog opens on #{mode}", %{conn: conn} do
      template = insert(:app_template, exposure_mode: unquote(mode))

      {:ok, view, _html} = live(conn, ~p"/catalog?template=#{template.id}")

      assert has_element?(view, "#deploy-access option[value=#{unquote(mode)}][selected]")

      for other <-
            ~w(public sso_protected private host host_network service) --
              [to_string(unquote(mode))] do
        refute has_element?(view, "#deploy-access option[value=#{other}][selected]")
      end
    end
  end
end
