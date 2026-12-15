defmodule Homelab.Catalog.ImageTag do
  @moduledoc """
  A container tag taken apart into the version it names and the variant it belongs to.

  `php:8.3.14-fpm-alpine` is version `8.3.14` of the `-fpm-alpine` variant, and the
  next version of it is `8.3.15-fpm-alpine` -- not `8.3.15-cli`, which is a different
  program. Composer cannot read the whole tag (`-fpm-alpine` is not a stability it
  knows), so the rule is: the version is the **longest leading run of `-`-separated
  parts that `Homelab.Catalog.Version` normalizes**, and whatever follows is the variant.
  No list of known suffixes is involved; Composer decides where the version ends.

      8.3.14-fpm-alpine     -> 8.3.14        + -fpm-alpine
      1.0.0-rc1-alpine      -> 1.0.0-rc1     + -alpine        (an RC of the alpine variant)
      16-bookworm           -> 16            + -bookworm
      4.0.19.2979-ls300     -> 4.0.19.2979   + (none), build 300
      v1.60.1               -> v1.60.1       + (none)
      latest, sha-798f815   -> not a version

  A tag that does not start with a version (`latest`, `bookworm`, a commit hash,
  `amd64-4.0.19`) has `version: nil`. That is a fact about the tag, not a failure:
  those images are followed by digest, not by version number.

  ## Builds

  linuxserver.io ends its tags in `-lsN`, its own counter of image builds of one
  upstream version: `4.0.19.2979-ls300` and `4.0.19.2979-ls301` are the same program
  rebuilt. A trailing `-lsN` after a version is therefore the tag's `build`, not part
  of its variant, so successive builds stay in one stream. No other suffix is treated
  this way.
  """

  alias Homelab.Catalog.Version

  @enforce_keys [:tag]
  defstruct [:tag, :version, :core, :variant, :build, :stability, :precision]

  @type t :: %__MODULE__{
          tag: String.t(),
          version: String.t() | nil,
          core: String.t() | nil,
          variant: String.t() | nil,
          build: non_neg_integer() | nil,
          stability: Version.stability() | nil,
          precision: pos_integer() | nil
        }

  @doc """
  Parses a tag.

  `version` is Composer's normalized form, `core` the version as written, `variant`
  the rest (`""` when there is none), `build` the linuxserver.io `-lsN` build number
  when there is one, and `precision` how many numeric parts the tag spells out (`16`
  is 1, `8.3` is 2, `8.3.14` is 3) -- the difference between a tag that floats across
  minor releases and one that names a single release.
  """
  @spec parse(String.t()) :: t()
  def parse(tag) when is_binary(tag) do
    all_parts = String.split(tag, "-")
    {parts, build} = split_build(all_parts)

    case parse_parts(tag, parts) do
      %__MODULE__{version: nil} -> parse_parts(tag, all_parts)
      parsed -> %{parsed | build: build}
    end
  end

  @doc "True when the tag names a version."
  @spec versioned?(t()) :: boolean()
  def versioned?(%__MODULE__{version: version}), do: version != nil

  @doc "True when the tag names a version below stable: alpha, beta, RC or dev."
  @spec prerelease?(t()) :: boolean()
  def prerelease?(%__MODULE__{stability: stability}), do: stability not in [nil, :stable]

  defp split_build([_, _ | _] = parts) do
    case Regex.run(~r/^ls(\d+)$/, List.last(parts)) do
      [_, number] -> {Enum.drop(parts, -1), String.to_integer(number)}
      nil -> {parts, nil}
    end
  end

  defp split_build(parts), do: {parts, nil}

  defp parse_parts(tag, parts) do
    found =
      Enum.find_value(length(parts)..1//-1, fn take ->
        core = parts |> Enum.take(take) |> Enum.join("-")

        case Version.normalize(core) do
          {:ok, "dev-" <> _} -> nil
          {:ok, normalized} -> {core, normalized, Enum.drop(parts, take)}
          {:error, :invalid} -> nil
        end
      end)

    case found do
      {core, normalized, rest} ->
        %__MODULE__{
          tag: tag,
          version: normalized,
          core: core,
          variant: variant(rest),
          stability: Version.stability(normalized),
          precision: precision(core)
        }

      nil ->
        %__MODULE__{tag: tag}
    end
  end

  defp variant([]), do: ""
  defp variant(rest), do: "-" <> Enum.join(rest, "-")

  defp precision(core) do
    case Regex.run(~r/^v?(\d+(?:\.\d+)*)/i, core) do
      [_, numbers] -> numbers |> String.split(".") |> length()
      nil -> nil
    end
  end
end
