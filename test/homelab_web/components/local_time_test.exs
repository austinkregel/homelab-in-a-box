defmodule HomelabWeb.LocalTimeTest do
  @moduledoc """
  A `<time>` whose text the browser writes takes nothing from a patch but its `data-`
  attributes, so the instant is on one of those.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias HomelabWeb.LocalTime

  test "carries its instant and its UTC text where a patch reaches them" do
    assigns = %{at: ~U[2026-12-18 04:00:00Z]}

    time =
      ~H"""
      <LocalTime.local_time id="at" at={@at} format="short" />
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("time#at[phx-update=ignore]")

    assert LazyHTML.attribute(time, "data-at") == ["2026-12-18T04:00:00Z"]
    assert LazyHTML.attribute(time, "data-utc-text") == ["Dec 18, 04:00 UTC"]
    assert LazyHTML.attribute(time, "datetime") == ["2026-12-18T04:00:00Z"]
    assert time |> LazyHTML.text() |> String.trim() == "Dec 18, 04:00 UTC"
  end
end
