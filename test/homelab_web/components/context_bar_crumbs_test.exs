defmodule HomelabWeb.ContextBarCrumbsTest do
  @moduledoc """
  A context bar crumb is a link when it has a destination and the same words as plain text
  when its destination is false or nil. A crumb with no destination attribute at all raises.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import HomelabWeb.DesignComponents

  defp parse(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp find(doc, selector), do: LazyHTML.query(doc, selector)
  defp count(doc, selector), do: doc |> find(selector) |> Enum.count()
  defp attrs(doc, selector, name), do: doc |> find(selector) |> LazyHTML.attribute(name)
  defp text(doc, selector), do: doc |> find(selector) |> LazyHTML.text() |> String.trim()

  test "a crumb whose destination is false or nil is text, in its place among the links" do
    assigns = %{}

    doc =
      parse(~H"""
      <.context_bar id="ctx" title="linuxserver/plex">
        <:crumb id="c-apps" navigate={false}>Apps</:crumb>
        <:crumb id="c-space" patch={nil}>Media</:crumb>
        <:crumb id="c-app" navigate="/deployments/1">plex</:crumb>
      </.context_bar>
      """)

    assert count(doc, "#ctx .hl-crumbs > span#c-apps") == 1
    assert count(doc, "#ctx .hl-crumbs > span#c-space") == 1
    assert text(doc, "#c-apps") == "Apps"
    assert text(doc, "#c-space") == "Media"
    assert count(doc, "#ctx span[navigate], #ctx span[patch], #ctx span[href]") == 0
    assert attrs(doc, "#ctx .hl-crumbs > a", "href") == ["/deployments/1"]
    assert attrs(doc, "#ctx .hl-crumbs > a", "id") == ["c-app"]
    assert count(doc, "#ctx .hl-crumbs > .hl-crumb-sep") == 3
    assert text(doc, "#ctx .hl-crumbs > strong") == "linuxserver/plex"

    ids =
      doc
      |> find("#ctx .hl-crumbs > [id]")
      |> LazyHTML.attribute("id")

    assert ids == ["c-apps", "c-space", "c-app"]
  end

  test "a crumb with navigate, patch or href is a link" do
    assigns = %{}

    doc =
      parse(~H"""
      <.context_bar id="ctx" title="plex">
        <:crumb navigate="/apps">Apps</:crumb>
        <:crumb patch="/spaces/3">Media</:crumb>
        <:crumb href="/backups">Backups</:crumb>
      </.context_bar>
      """)

    assert attrs(doc, "#ctx .hl-crumbs > a", "href") == ["/apps", "/spaces/3", "/backups"]
    assert count(doc, "#ctx .hl-crumbs > span:not(.hl-crumb-sep)") == 0
  end

  test "a crumb with no navigate, patch or href raises" do
    assigns = %{}

    assert_raise ArgumentError, ~r/crumb needs navigate, patch or href/, fn ->
      rendered_to_string(~H"""
      <.context_bar id="ctx" title="plex">
        <:crumb navgate="/apps">Apps</:crumb>
      </.context_bar>
      """)
    end
  end
end
