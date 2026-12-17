defmodule HomelabWeb.FlashStackTest do
  @moduledoc """
  An info and an error flash shown together sit one under the other in the top-right
  corner, rather than each being pinned to the same spot on top of the other.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias HomelabWeb.Layouts

  test "the group holds the corner and stacks its flashes" do
    assigns = %{}

    doc =
      ~H|<Layouts.flash_group flash={%{"info" => "Saved.", "error" => "Failed."}} />|
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    group = LazyHTML.query(doc, "#flash-group")

    assert MapSet.subset?(MapSet.new(~w(fixed top-4 right-4 flex flex-col)), classes(group)),
           "#flash-group is not the fixed stack: #{inspect(MapSet.to_list(classes(group)))}"

    for id <- ~w(flash-info flash-error client-error server-error) do
      flash = LazyHTML.query(doc, "#flash-group > ##{id}")
      assert Enum.count(flash) == 1, "##{id} is not a child of the group"

      refute "fixed" in classes(flash),
             "##{id} is positioned on its own, so it lands on top of the others"
    end
  end

  defp classes(node) do
    node |> LazyHTML.attribute("class") |> Enum.flat_map(&String.split/1) |> MapSet.new()
  end
end
