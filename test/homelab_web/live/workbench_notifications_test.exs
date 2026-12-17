defmodule HomelabWeb.WorkbenchNotificationsTest do
  @moduledoc """
  The Workbench renders the app shell like every other page, so its notifications button
  counts what is unread and its dropdown lists the notifications, from the values the
  `:notifications` on_mount hook assigns.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Phoenix.LiveViewTest

  setup do
    workbench = Application.get_env(:homelab, :workbench)

    root =
      Path.join(
        System.tmp_dir!(),
        "workbench-notifications-test-#{System.unique_integer([:positive])}"
      )

    Application.put_env(:homelab, :workbench, Keyword.put(workbench, :root, root))

    on_exit(fn ->
      Application.put_env(:homelab, :workbench, workbench)
      File.rm_rf(root)
    end)

    :ok
  end

  test "the notifications button counts what is unread", %{conn: conn, user: user} do
    insert(:notification, user: user, title: "Orphan detected", severity: "warning")

    {:ok, view, _html} = live(conn, ~p"/workbench")

    assert has_element?(view, ~s(#notif-button[aria-label="Notifications, 1 unread"]))
    assert has_element?(view, "#notif-button > #notif-count", "1")
  end

  test "the dropdown lists the notifications", %{conn: conn, user: user} do
    insert(:notification, user: user, title: "Orphan detected", severity: "warning")

    {:ok, view, _html} = live(conn, ~p"/workbench")

    assert has_element?(view, "#notif-dropdown button[phx-click=notif-open]", "Orphan detected")
  end
end
