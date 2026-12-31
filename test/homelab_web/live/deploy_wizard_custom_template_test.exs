defmodule HomelabWeb.DeployWizardCustomTemplateTest do
  @moduledoc """
  A custom image becomes an app template when the operator picks it. When that template
  can't be saved, the wizard says why and stays on the app step, rather than carrying an
  unsaved template into a deploy that has no template to point at.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Homelab.Catalog

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)
    :ok
  end

  test "a custom app whose template can't be saved is refused with the reason", %{conn: conn} do
    # An app template's name is at most 255 characters.
    name = String.duplicate("a", 256)

    {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

    view
    |> form("#wizard-custom-form", %{"image" => "nginx:1.25", "name" => name})
    |> render_submit()

    assert has_element?(view, "#flash-error", "Name should be at most 255 character(s)")
    assert has_element?(view, "#wizard-step-app")
    refute has_element?(view, "#wizard-step-network")
    assert {:error, :not_found} = Catalog.get_app_template_by_slug(String.duplicate("a", 256))
  end

  test "a custom app whose template saves goes on to the network step", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

    view
    |> form("#wizard-custom-form", %{"image" => "nginx:1.25", "name" => "Edge Proxy"})
    |> render_submit()

    assert has_element?(view, "#wizard-step-network")
    assert {:ok, template} = Catalog.get_app_template_by_slug("edge-proxy")
    assert template.image == "nginx:1.25"
  end
end
