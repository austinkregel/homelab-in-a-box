defmodule Homelab.Networking.CidrTest do
  use ExUnit.Case, async: true

  alias Homelab.Networking.Cidr

  defp block(text) do
    {:ok, block} = Cidr.parse(text)
    block
  end

  defp first_free(range, length, taken) do
    case Cidr.first_free(block(range), length, Enum.map(taken, &block/1)) do
      {:ok, block} -> Cidr.to_string(block)
      :none -> :none
    end
  end

  test "parse/1 takes an address with or without a length, and nothing else" do
    assert Cidr.to_string(block("10.1.2.3/16")) == "10.1.2.3/16"
    assert Cidr.to_string(block("10.1.2.3")) == "10.1.2.3/32"
    assert Cidr.to_string(block("0.0.0.0/0")) == "0.0.0.0/0"

    for text <- ["", "10.0.0/8", "10.0.0.0/33", "10.0.0.0/", "10.0.0.0/8/8", "fd00::/8", "a/8"],
        do: assert({text, Cidr.parse(text)} == {text, :error})
  end

  test "a block is aligned when it starts on a multiple of its size" do
    assert Cidr.aligned?(block("10.201.0.0/16"))
    refute Cidr.aligned?(block("10.201.1.0/16"))
    assert Cidr.to_string(Cidr.normalize(block("10.201.1.7/16"))) == "10.201.0.0/16"
  end

  test "overlap?/2 whichever of the two is the larger" do
    assert Cidr.overlap?(block("10.0.0.0/8"), block("10.201.3.0/26"))
    assert Cidr.overlap?(block("10.201.3.0/26"), block("10.0.0.0/8"))
    refute Cidr.overlap?(block("10.201.3.0/26"), block("10.201.3.64/26"))
    refute Cidr.covers?(block("10.201.3.0/26"), block("10.0.0.0/8"))
    assert Cidr.covers?(block("0.0.0.0/0"), block("10.0.0.0/8"))
  end

  describe "first_free/3" do
    test "starts at the front, and fills a gap before it goes on" do
      assert first_free("10.201.0.0/16", 26, []) == "10.201.0.0/26"
      assert first_free("10.201.0.0/16", 26, ["10.201.0.0/26"]) == "10.201.0.64/26"

      taken = ["10.201.0.0/26", "10.201.0.128/26", "10.201.0.192/26"]
      assert first_free("10.201.0.0/16", 26, taken) == "10.201.0.64/26"
    end

    test "passes over what is taken, larger or smaller than a block, in any order" do
      assert first_free("10.201.0.0/16", 26, ["10.201.0.70/32", "10.201.0.0/26"]) ==
               "10.201.0.128/26"

      assert first_free("10.201.0.0/16", 26, ["10.201.0.0/20"]) == "10.201.16.0/26"
      assert first_free("10.201.0.0/16", 26, ["10.0.0.0/8"]) == :none
    end

    test "has none left once every block is taken, and the last one before that" do
      blocks = for n <- 0..3, do: "10.201.5.#{n * 64}/26"
      assert first_free("10.201.5.0/24", 26, Enum.take(blocks, 3)) == "10.201.5.192/26"
      assert first_free("10.201.5.0/24", 26, blocks) == :none
    end

    test "is not troubled by what is outside the range" do
      assert first_free("10.201.0.0/16", 26, ["10.202.0.0/16", "192.168.0.0/16"]) ==
               "10.201.0.0/26"
    end
  end
end
