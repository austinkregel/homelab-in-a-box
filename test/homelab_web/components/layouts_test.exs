defmodule HomelabWeb.LayoutsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias HomelabWeb.Layouts

  test "app places the context bar above the column and the footer under it" do
    assigns = %{}

    doc =
      ~H"""
      <Layouts.app flash={%{}} system_status={:monitor_not_running}>
        <:context>
          <div id="page-context">context</div>
        </:context>
        <p id="page-body">body</p>
        <:footer>
          <div id="page-footer">footer</div>
        </:footer>
      </Layouts.app>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    order =
      doc
      |> LazyHTML.query("#app-main > *")
      |> Enum.map(fn node -> node |> LazyHTML.attribute("id") |> List.first() end)

    classes =
      doc
      |> LazyHTML.query("#app-main > *")
      |> Enum.map(fn node -> node |> LazyHTML.attribute("class") |> List.first() end)

    assert order == ["page-context", nil, "page-footer"]
    assert Enum.at(classes, 1) == "hl-column"
    assert doc |> LazyHTML.query("#app-main > .hl-column > #page-body") |> Enum.count() == 1
  end

  test "app without a signed-in user leaves out the user row and its notifications" do
    assigns = %{}

    doc =
      ~H"""
      <Layouts.app flash={%{}} system_status={:monitor_not_running}>
        <p>body</p>
      </Layouts.app>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert doc |> LazyHTML.query("#sidebar-user") |> Enum.count() == 0
    assert doc |> LazyHTML.query("#sidebar-nav p.hl-subtle") |> LazyHTML.text() =~ "No spaces yet"
    assert doc |> LazyHTML.query("#theme-switch > button") |> Enum.count() == 3
  end
end
