defmodule HomelabWeb.ActivityCountTest do
  @moduledoc """
  The Activity page lists the newest 100 events. Its header counts the events it lists,
  and when there are more than it lists it says how many of how many, from a count of
  every event. Warnings and errors are counted over the events listed.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Homelab.Audit.ActivityLog
  alias Homelab.Repo

  defp insert_events(count, action) do
    now = DateTime.utc_now()

    rows =
      for i <- 1..count do
        %{
          action: action,
          resource_type: "deployment",
          metadata: %{},
          inserted_at: DateTime.add(now, -i, :second)
        }
      end

    Repo.insert_all(ActivityLog, rows)
  end

  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  test "with fewer events than the page lists, the header counts them all", %{conn: conn} do
    insert_events(42, "deploy.info")

    {:ok, view, _html} = live(conn, ~p"/activity")

    assert text(view, "#activity-count") == "42 events"
  end

  test "with exactly as many events as the page lists, the header counts them all", %{
    conn: conn
  } do
    insert_events(100, "deploy.info")

    {:ok, view, _html} = live(conn, ~p"/activity")

    assert text(view, "#activity-count") == "100 events"
  end

  test "with more events than the page lists, the header says how many of how many", %{
    conn: conn
  } do
    insert_events(342, "deploy.info")

    {:ok, view, _html} = live(conn, ~p"/activity")

    assert text(view, "#activity-count") == "Latest 100 of 342 events"

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#activity-list > *")
           |> Enum.count() == 100
  end

  test "warnings and errors are counted over the events listed", %{conn: conn} do
    # Older than every info event below, so outside the newest 100.
    now = DateTime.utc_now()

    Repo.insert_all(ActivityLog, [
      %{
        action: "deploy.error",
        resource_type: "deployment",
        metadata: %{},
        inserted_at: DateTime.add(now, -3600, :second)
      }
    ])

    insert_events(100, "deploy.info")

    {:ok, view, _html} = live(conn, ~p"/activity")

    assert text(view, "#activity-count") == "Latest 100 of 101 events"
    refute has_element?(view, "#activity-errors")
  end
end
