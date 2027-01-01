defmodule Homelab.Networking.Cidr do
  @moduledoc """
  Arithmetic on blocks of IPv4 addresses: `{address, length}`, where `address` is the block's
  first address as a number and `length` its prefix length.
  """

  import Bitwise

  @type block :: {non_neg_integer(), 0..32}

  @doc """
  The block `text` names (`"10.0.0.0/16"`), or `:error` when it is no IPv4 one. An address
  without a length is a block of one. `aligned?/1` needs the address as written, so one that
  is not the first of its block is kept: `normalize/1` gives the block it is in.
  """
  @spec parse(String.t()) :: {:ok, block()} | :error
  def parse(text) do
    case String.split(text, "/") do
      [address] -> with {:ok, number} <- address(address), do: {:ok, {number, 32}}
      [address, length] -> parse(address, Integer.parse(length))
      _ -> :error
    end
  end

  defp parse(address, {length, ""}) when length in 0..32,
    do: with({:ok, number} <- address(address), do: {:ok, {number, length}})

  defp parse(_address, _length), do: :error

  @doc "An IPv4 address as a number."
  @spec address(String.t()) :: {:ok, non_neg_integer()} | :error
  def address(text) do
    case :inet.parse_ipv4strict_address(String.to_charlist(text)) do
      {:ok, {a, b, c, d}} -> {:ok, (a <<< 24) + (b <<< 16) + (c <<< 8) + d}
      {:error, :einval} -> :error
    end
  end

  @spec to_string(block()) :: String.t()
  def to_string({first, length}), do: "#{format_address(first)}/#{length}"

  @doc "The number of an address in dotted form."
  @spec format_address(non_neg_integer()) :: String.t()
  def format_address(number) do
    for(shift <- [24, 16, 8, 0], do: number >>> shift &&& 255) |> Enum.join(".")
  end

  @spec normalize(block()) :: block()
  def normalize({address, length}), do: {address - rem(address, size(length)), length}

  @doc "Whether the block starts on a multiple of its size, as a block has to."
  @spec aligned?(block()) :: boolean()
  def aligned?(block), do: normalize(block) == block

  @doc "The lower and the upper half of a block."
  @spec halves(block()) :: {block(), block()}
  def halves({first, length}) when length < 32,
    do: {{first, length + 1}, {first + size(length + 1), length + 1}}

  @doc "Whether all of `inner` is in `outer`."
  @spec covers?(block(), block()) :: boolean()
  def covers?({outer, outer_length}, {inner, inner_length}),
    do:
      outer_length <= inner_length and
        outer >>> (32 - outer_length) == inner >>> (32 - outer_length)

  @doc "Whether the two have an address in common: of two blocks, one is then in the other."
  @spec overlap?(block(), block()) :: boolean()
  def overlap?(one, other), do: covers?(one, other) or covers?(other, one)

  @doc """
  The first block of `length` in `range` that overlaps none of `taken`, or `:none`.
  """
  @spec first_free(block(), 0..32, [block()]) :: {:ok, block()} | :none
  def first_free({start, _length} = range, length, taken),
    do: search(range, {start, length}, Enum.filter(taken, &overlap?(&1, range)))

  defp search(range, {address, length} = candidate, taken) do
    in_the_way = Enum.find(taken, &overlap?(&1, candidate))

    cond do
      not covers?(range, candidate) -> :none
      in_the_way == nil -> {:ok, candidate}
      true -> search(range, {next(address, length, in_the_way), length}, taken)
    end
  end

  # The first address after both the candidate and what is in its way, which ends on a
  # multiple of `length` whenever it is the larger of the two.
  defp next(address, length, in_the_way) do
    {first, taken_length} = normalize(in_the_way)
    max(address + size(length), first + size(taken_length))
  end

  defp size(length), do: 1 <<< (32 - length)
end
