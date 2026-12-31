defmodule HomelabWeb.OneLineInputTest do
  use ExUnit.Case, async: true

  alias HomelabWeb.OneLineInput

  test "keeps the lines of a value that comes back without its line ends" do
    for value <- ["a\nb\n", "a\r\nb", "\n"] do
      assert OneLineInput.typed(value, String.replace(value, ["\r", "\n"], "")) == value
    end
  end

  test "takes over what was typed" do
    assert OneLineInput.typed("a\nb", "abc") == "abc"
    assert OneLineInput.typed("a\nb", "") == ""
    assert OneLineInput.typed("ab", "ab ") == "ab "
    assert OneLineInput.typed(nil, "x") == "x"
  end
end
