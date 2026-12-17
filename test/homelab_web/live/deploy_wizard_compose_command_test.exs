defmodule HomelabWeb.DeployWizardComposeCommandTest do
  @moduledoc """
  A compose file's emptied entrypoint and command, carried through the wizard's import
  onto the template the deployment inherits from, and a string command the import
  refuses, shown on the page.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Catalog.AppTemplate
  alias Homelab.Repo

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:deploy, fn _spec -> {:ok, "svc_1"} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:error, :not_found} end)

    Homelab.Mocks.DnsProvider
    |> stub(:list_records, fn _zone -> {:ok, []} end)
    |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)
    |> stub(:update_record, fn _zone, _id, _record -> {:ok, %{id: "rec_1"}} end)
    |> stub(:delete_record, fn _zone, _id -> :ok end)

    %{tenant: insert(:tenant)}
  end

  defp submit_compose(conn, yaml) do
    {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=compose")

    view
    |> form("form[phx-submit=parse_compose]", %{"compose_yaml" => yaml})
    |> render_submit()

    view
  end

  test "an emptied entrypoint and command reach the template as empty lists", %{
    conn: conn,
    tenant: tenant
  } do
    view =
      submit_compose(conn, """
      services:
        cleared:
          image: app:latest
          entrypoint: ""
          command: []
      """)

    render_click(view, "deploy_compose", %{
      "tenant_id" => to_string(tenant.id),
      "exposure_mode" => "service",
      "domain" => ""
    })

    template = Repo.get_by!(AppTemplate, slug: "cleared")
    assert template.entrypoint == []
    assert template.command == []
  end

  test "a string command with shell syntax is refused on the page", %{conn: conn} do
    view =
      submit_compose(conn, """
      services:
        app:
          image: app:latest
          command: migrate && serve
      """)

    assert has_element?(view, "#wizard-compose-error")
    refute Repo.get_by(AppTemplate, slug: "app")
  end
end
