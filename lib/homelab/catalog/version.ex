defmodule Homelab.Catalog.Version do
  @moduledoc """
  Version strings, ordered and constrained the way Composer does it.

  A port of `composer/semver` 3.6.1 (`VersionParser`, `Constraint`, `Semver::sort`) and
  of PHP's own `version_compare/2`, which Composer delegates every comparison to.
  Composer is the reference because its parser accepts what real projects actually
  publish -- `v1.2`, `1.2.3.4`, `2024.03.15`, `1.0.0-RC1`, `1.0-beta.2` -- where strict
  SemVer (Elixir's `Version`) rejects anything that is not exactly three parts.

  It is tested against Composer itself, not against a reading of it:
  `test/fixtures/composer_semver/expected.json` is what Composer answered for its own
  test-provider data and for ~1,100 real container tags, and the test suite asserts
  this module answers the same.

  ## What is ported, and what is not

  Ported: `normalize/1`, `stability/1` (Composer's `parseStability`), `compare/2` (PHP
  `version_compare`), constraint parsing (`^ ~ * x - , || < <= > >= = != <>`, `@stability`
  flags) and `sort/1`.

  Not ported: Composer's alias handling beyond stripping `as`, branch aliases, and the
  interval/compiled-constraint optimisations -- none change whether a version matches.

  ## A container tag is not a version

  Composer rejects `8.3.14-fpm-alpine`; `-fpm-alpine` is not a stability it knows. Taking
  a tag apart into a version and the variant it belongs to is `Homelab.Catalog.ImageTag`'s
  job; this module only ever sees the version part.
  """

  @modifier "[._-]?(?:(stable|beta|b|RC|alpha|a|patch|pl|p)((?:[.-]?\\d+)*+)?)?([.-]?dev)?"

  @classical Regex.compile!(
               "^v?(\\d{1,5}+)(\\.\\d++)?(\\.\\d++)?(\\.\\d++)?" <> @modifier <> "$",
               "i"
             )
  @date_based Regex.compile!(
                "^v?(\\d{4}(?:[.:-]?\\d{2}){1,6}(?:[.:-]?\\d{1,3}){0,2})" <> @modifier <> "$",
                "i"
              )
  @stability_tail Regex.compile!(@modifier <> "(?:\\+.*)?$", "i")
  @modifier_tail Regex.compile!("-" <> @modifier <> "$", "i")

  @version_regex "v?(\\d++)(?:\\.(\\d++))?(?:\\.(\\d++))?(?:\\.(\\d++))?(?:" <>
                   @modifier <> "|\\.([xX*][.-]?dev))(?:\\+[^\\s]+)?"

  @tilde Regex.compile!("^~>?" <> @version_regex <> "$", "i")
  @caret Regex.compile!("^\\^" <> @version_regex <> "($)", "i")
  @x_range ~r/^v?(\d++)(?:\.(\d++))?(?:\.(\d++))?(?:\.[xX*])++$/
  @hyphen Regex.compile!(
            "^(?P<from>" <> @version_regex <> ") +- +(?P<to>" <> @version_regex <> ")($)",
            "i"
          )

  @stabilities "stable|RC|beta|alpha|dev"
  @stability_flag Regex.compile!("@(?:" <> @stabilities <> ")$", "i")
  @constraint_stability_flag Regex.compile!("^([^,\\s]*?)@(" <> @stabilities <> ")$", "i")

  @type stability :: :stable | :rc | :beta | :alpha | :dev

  @typedoc """
  A parsed constraint. `:any` matches everything; `{:cmp, op, version}` compares against
  a normalized version; `:and`/`:or` combine.
  """
  @type constraint ::
          :any
          | {:cmp, :eq | :ne | :lt | :le | :gt | :ge, String.t()}
          | {:and, [constraint()]}
          | {:or, [constraint()]}

  # ------------------------------------------------------------------
  # Normalizing
  # ------------------------------------------------------------------

  @doc """
  Composer's normalized form: four numeric segments plus a stability suffix, or a
  `dev-` branch name.

      iex> Homelab.Catalog.Version.normalize("v1.2")
      {:ok, "1.2.0.0"}

      iex> Homelab.Catalog.Version.normalize("1.0.0-rc1")
      {:ok, "1.0.0.0-RC1"}

      iex> Homelab.Catalog.Version.normalize("8.3.14-fpm-alpine")
      {:error, :invalid}
  """
  @spec normalize(String.t()) :: {:ok, String.t()} | {:error, :invalid}
  def normalize(version) when is_binary(version) do
    version
    |> String.trim()
    |> strip_alias()
    |> strip_stability_flag()
    |> do_normalize()
  end

  defp strip_alias(version) do
    case Regex.run(~r/^([^,\s]++) ++as ++([^,\s]++)$/, version) do
      [_, source, _alias] -> source
      nil -> version
    end
  end

  defp strip_stability_flag(version) do
    case Regex.run(@stability_flag, version) do
      [flag] -> binary_part(version, 0, byte_size(version) - byte_size(flag))
      nil -> version
    end
  end

  defp do_normalize(version) when version in ["master", "trunk", "default"],
    do: {:ok, "dev-" <> version}

  defp do_normalize(version) do
    # Composer matches the `dev-` prefix case-insensitively and rewrites it lowercase.
    case version do
      <<prefix::binary-size(4), rest::binary>> ->
        if String.downcase(prefix) == "dev-",
          do: {:ok, "dev-" <> rest},
          else: version |> strip_build_metadata() |> normalize_numeric()

      _ ->
        version |> strip_build_metadata() |> normalize_numeric()
    end
  end

  defp strip_build_metadata(version) do
    case Regex.run(~r/^([^,\s+]++)\+[^\s]++$/, version) do
      [_, base] -> base
      nil -> version
    end
  end

  defp normalize_numeric(version) do
    cond do
      match = run_padded(@classical, version, 8) ->
        [_, major, minor, patch, build | modifier] = match
        base = major <> or_zero(minor) <> or_zero(patch) <> or_zero(build)
        {:ok, apply_modifier(base, modifier)}

      match = run_padded(@date_based, version, 5) ->
        [_, date | modifier] = match
        {:ok, apply_modifier(String.replace(date, ~r/\D/, "."), modifier)}

      true ->
        normalize_dev_suffix(version)
    end
  end

  defp or_zero(""), do: ".0"
  defp or_zero(segment), do: segment

  # `[stability word, its numbers, dev marker]`, as Composer's `$matches[$index..+2]`.
  defp apply_modifier(base, ["stable", _numbers, _dev]), do: base

  defp apply_modifier(base, [word, numbers, dev]) do
    with_stability =
      if word == "",
        do: base,
        else: base <> "-" <> expand_stability(word) <> ltrim_dots_and_dashes(numbers)

    if dev == "", do: with_stability, else: with_stability <> "-dev"
  end

  defp expand_stability(word) do
    case String.downcase(word) do
      "a" -> "alpha"
      "b" -> "beta"
      "p" -> "patch"
      "pl" -> "patch"
      "rc" -> "RC"
      other -> other
    end
  end

  # A version that only ends in `-dev` is a numeric branch (`2.1.x-dev`) when what
  # precedes it is numeric; anything else would need a `dev-` prefix to be valid.
  defp normalize_dev_suffix(version) do
    with [_, name] <- Regex.run(~r/(.*?)[.-]?dev$/i, version),
         branch = normalize_branch(name),
         false <- String.contains?(branch, "dev-") do
      {:ok, branch}
    else
      _ -> {:error, :invalid}
    end
  end

  @doc false
  @spec normalize_branch(String.t()) :: String.t()
  def normalize_branch(name) do
    name = String.trim(name)

    case Regex.run(
           ~r/^v?(\d++)(\.(?:\d++|[xX*]))?(\.(?:\d++|[xX*]))?(\.(?:\d++|[xX*]))?$/i,
           name
         ) do
      [_ | groups] ->
        padded = groups ++ List.duplicate(".x", 4 - length(groups))

        padded
        |> Enum.map_join(&String.replace(&1, ["*", "X"], "x"))
        |> String.replace("x", "9999999")
        |> Kernel.<>("-dev")

      nil ->
        "dev-" <> name
    end
  end

  # ------------------------------------------------------------------
  # Stability
  # ------------------------------------------------------------------

  @doc """
  Which release channel a version string belongs to.

      iex> Homelab.Catalog.Version.stability("1.0.0-beta.2")
      :beta

      iex> Homelab.Catalog.Version.stability("2.4.0")
      :stable
  """
  @spec stability(String.t()) :: stability()
  def stability(version) when is_binary(version) do
    version = Regex.replace(~r/#.+$/, version, "")

    if String.starts_with?(version, "dev-") or String.ends_with?(version, "-dev") do
      :dev
    else
      case run_padded(@stability_tail, String.downcase(version), 4) do
        [_, _word, _numbers, dev] when dev != "" -> :dev
        [_, word, _, _] when word in ["beta", "b"] -> :beta
        [_, word, _, _] when word in ["alpha", "a"] -> :alpha
        [_, "rc", _, _] -> :rc
        _ -> :stable
      end
    end
  end

  # ------------------------------------------------------------------
  # Comparing
  # ------------------------------------------------------------------

  @doc """
  Compares two normalized versions exactly as PHP's `version_compare/2` does.

      iex> Homelab.Catalog.Version.compare("1.0.0.0-RC1", "1.0.0.0")
      :lt
  """
  @spec compare(String.t(), String.t()) :: :lt | :eq | :gt
  def compare(a, b) when is_binary(a) and is_binary(b) do
    case php_version_compare(a, b) do
      -1 -> :lt
      0 -> :eq
      1 -> :gt
    end
  end

  defp php_version_compare("", ""), do: 0
  defp php_version_compare("", _), do: -1
  defp php_version_compare(_, ""), do: 1

  defp php_version_compare(a, b) do
    walk_segments(canonical_segments(a), canonical_segments(b))
  end

  # A leading `#` marks PHP's internal "#N#" sentinel, which is never canonicalized.
  defp canonical_segments("#" <> _ = sentinel), do: [sentinel]
  defp canonical_segments(version), do: version |> canonicalize() |> String.split(".")

  defp walk_segments([a | rest_a], [b | rest_b]) do
    case compare_segment(a, b) do
      0 -> walk_tail(rest_a, rest_b)
      result -> result
    end
  end

  # PHP stops when either side runs out of segments. If the longer side's next segment
  # is numeric it wins outright; if it is a word, that word is weighed against "#N#"
  # (a plain number), which is why `1.0` > `1.0-RC1` but `1.0` < `1.0-patch1`.
  defp walk_tail([], []), do: 0
  defp walk_tail([_ | _] = rest_a, [_ | _] = rest_b), do: walk_segments(rest_a, rest_b)

  defp walk_tail([next | _] = rest_a, []) do
    if digit_start?(next), do: 1, else: php_version_compare(Enum.join(rest_a, "."), "#N#")
  end

  defp walk_tail([], [next | _] = rest_b) do
    if digit_start?(next), do: -1, else: php_version_compare("#N#", Enum.join(rest_b, "."))
  end

  defp compare_segment(a, b) do
    case {digit_start?(a), digit_start?(b)} do
      {true, true} -> sign(leading_integer(a) - leading_integer(b))
      {false, false} -> sign(special_order(a) - special_order(b))
      {true, false} -> sign(special_order("#N#") - special_order(b))
      {false, true} -> sign(special_order(a) - special_order("#N#"))
    end
  end

  defp digit_start?(<<c, _::binary>>) when c in ?0..?9, do: true
  defp digit_start?(_), do: false

  defp leading_integer(segment) do
    {n, _} = Integer.parse(segment)
    n
  end

  # PHP matches each word by PREFIX against this table, first hit wins, so `abc` reads
  # as alpha and anything unlisted sorts below dev.
  @special_forms [
    {"dev", 0},
    {"alpha", 1},
    {"a", 1},
    {"beta", 2},
    {"b", 2},
    {"RC", 3},
    {"rc", 3},
    {"#", 4},
    {"pl", 5},
    {"p", 5}
  ]

  defp special_order(form) do
    Enum.find_value(@special_forms, -1, fn {name, order} ->
      if String.starts_with?(form, name), do: order
    end)
  end

  defp sign(n) when n < 0, do: -1
  defp sign(0), do: 0
  defp sign(_), do: 1

  # php_canonicalize_version: `-_+` become `.`, a `.` is inserted wherever digits and
  # non-digits meet, any other non-alphanumeric becomes `.`, and runs of `.` collapse.
  # The first character is copied as-is.
  defp canonicalize(<<first, rest::binary>>) do
    rest
    |> :binary.bin_to_list()
    |> Enum.reduce({[first], first}, fn char, {acc, previous} ->
      last_out = hd(acc)

      acc =
        cond do
          char in [?-, ?_, ?+] ->
            dot_unless(acc, last_out)

          (non_digit?(previous) and digit?(char)) or (digit?(previous) and non_digit?(char)) ->
            [char | dot_unless(acc, last_out)]

          not alnum?(char) ->
            dot_unless(acc, last_out)

          true ->
            [char | acc]
        end

      {acc, char}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> List.to_string()
  end

  defp dot_unless(acc, ?.), do: acc
  defp dot_unless(acc, _), do: [?. | acc]

  defp digit?(c), do: c in ?0..?9
  defp non_digit?(c), do: not digit?(c) and c != ?.
  defp alnum?(c), do: c in ?0..?9 or c in ?a..?z or c in ?A..?Z

  # ------------------------------------------------------------------
  # Constraints
  # ------------------------------------------------------------------

  @doc """
  Parses a Composer constraint string.

      iex> {:ok, c} = Homelab.Catalog.Version.parse_constraint("^1.2")
      iex> Homelab.Catalog.Version.satisfies("1.9.0", c)
      {:ok, true}
      iex> Homelab.Catalog.Version.satisfies("2.0.0", c)
      {:ok, false}
  """
  @spec parse_constraint(String.t()) ::
          {:ok, constraint()} | {:error, {:invalid_constraint, String.t()}}
  def parse_constraint(input) when is_binary(input) do
    groups =
      input
      |> String.trim()
      |> then(&Regex.split(~r/\s*\|\|?\s*/, &1))
      |> Enum.map(&parse_and_group/1)

    {:ok, combine(:or, groups)}
  catch
    {:invalid_constraint, _} = error -> {:error, error}
  end

  defp parse_and_group(group) do
    parts = Regex.split(~r/(?<!^|as|[=>< ,]) *(?<!-)[, ](?!-) *(?!,|as|$)/, group)
    parts |> Enum.flat_map(&parse_single/1) |> then(&combine(:and, &1))
  end

  defp combine(_kind, [single]), do: single
  defp combine(kind, many), do: {kind, many}

  defp parse_single(constraint) do
    {constraint, stability_modifier} =
      constraint |> strip_alias() |> strip_constraint_stability()

    constraint = strip_reference(constraint)

    cond do
      match = Regex.run(~r/^(v)?[xX*](\.[xX*])*$/i, constraint) ->
        if Enum.any?(tl(match), &(&1 != "")),
          do: [{:cmp, :ge, "0.0.0.0-dev"}],
          else: [:any]

      match = run_padded(@tilde, constraint, 9) ->
        tilde(constraint, match)

      match = run_padded(@caret, constraint, 10) ->
        caret(constraint, match)

      match = run_padded(@x_range, constraint, 4) ->
        x_range(match)

      match = run_padded(@hyphen, constraint, 20) ->
        hyphen(constraint, match)

      true ->
        basic(constraint, stability_modifier)
    end
  end

  defp strip_constraint_stability(constraint) do
    case Regex.run(@constraint_stability_flag, constraint) do
      [_, base, flag] ->
        base = if base == "", do: "*", else: base
        {base, if(flag == "stable", do: nil, else: flag)}

      nil ->
        {constraint, nil}
    end
  end

  defp strip_reference(constraint) do
    case Regex.run(~r/^(dev-[^,\s@]+?|[^,\s@]+?\.x-dev)#.+$/i, constraint) do
      [_, base] -> base
      nil -> constraint
    end
  end

  # Unsuffixed tilde constraints start below the version's own pre-releases (`-dev`);
  # a stability suffix makes the lower bound that exact version instead.
  defp tilde(constraint, [_, m1, m2, m3, m4, m5, _m6, m7, m8]) do
    if String.starts_with?(constraint, "~>") do
      throw({:invalid_constraint, constraint})
    end

    suffix = if m5 == "" and m7 == "" and m8 == "", do: "-dev", else: ""

    low = normalize!(drop_operator(constraint <> suffix), constraint)
    high = manipulate([m1, m2, m3, m4], max(1, tilde_position(m2, m3, m4, m8) - 1), 1) <> "-dev"
    [{:cmp, :ge, low}, {:cmp, :lt, high}]
  end

  # The last segment the tilde constraint spells out, one further for a stability suffix.
  defp tilde_position(m2, m3, m4, m8) do
    position =
      cond do
        m4 != "" -> 4
        m3 != "" -> 3
        m2 != "" -> 2
        true -> 1
      end

    if m8 != "", do: position + 1, else: position
  end

  # Caret allows changes that keep the left-most non-zero of major/minor/patch.
  defp caret(constraint, [_, m1, m2, m3, m4, m5, _m6, m7, m8, _end]) do
    position =
      cond do
        m1 != "0" or m2 == "" -> 1
        m2 != "0" or m3 == "" -> 2
        true -> 3
      end

    suffix = if m5 == "" and m7 == "" and m8 == "", do: "-dev", else: ""

    low = normalize!(drop_operator(constraint <> suffix), constraint)
    high = manipulate([m1, m2, m3, m4], position, 1) <> "-dev"
    [{:cmp, :ge, low}, {:cmp, :lt, high}]
  end

  # Composer's `substr($constraint, 1)`: drops the single `~` or `^`.
  defp drop_operator(<<_operator, rest::binary>>), do: rest

  defp x_range([_, m1, m2, m3]) do
    position =
      cond do
        m3 != "" -> 3
        m2 != "" -> 2
        true -> 1
      end

    groups = [m1, m2, m3, ""]
    low = manipulate(groups, position, 0) <> "-dev"
    high = manipulate(groups, position, 1) <> "-dev"

    if low == "0.0.0.0-dev",
      do: [{:cmp, :lt, high}],
      else: [{:cmp, :ge, low}, {:cmp, :lt, high}]
  end

  # Inclusive. A partial upper version accepts everything starting with what it names.
  defp hyphen(constraint, match) do
    m = fn i -> Enum.at(match, i) end
    low_suffix = if m.(6) == "" and m.(8) == "" and m.(9) == "", do: "-dev", else: ""
    low = normalize!(m.(1), constraint)

    [{:cmp, :ge, low <> low_suffix}, hyphen_upper(constraint, m)]
  end

  # An upper version naming its patch or a stability is exact; a shorter one is a prefix.
  defp hyphen_upper(constraint, m) do
    upper = normalize!(m.(10), constraint)

    if (m.(12) != "" and m.(13) != "") or m.(15) != "" or m.(17) != "" or m.(18) != "" do
      {:cmp, :le, upper}
    else
      position = if m.(12) == "", do: 1, else: 2
      {:cmp, :lt, manipulate([m.(11), m.(12), m.(13), m.(14)], position, 1) <> "-dev"}
    end
  end

  defp basic(constraint, stability_modifier) do
    [_, op, rest] = Regex.run(~r/^(<>|!=|>=?|<=?|==?)?\s*(.*)/, constraint, capture: :all)
    op_string = if op == "", do: "=", else: op

    version =
      rest
      |> basic_version(constraint)
      |> basic_bound(op_string, rest, stability_modifier)

    [{:cmp, operator(op_string), version}]
  end

  # A version that does not normalize may still be a `-dev` branch spelled backwards.
  defp basic_version(rest, constraint) do
    case normalize(rest) do
      {:ok, version} ->
        version

      {:error, :invalid} ->
        if String.ends_with?(rest, "-dev") and Regex.match?(~r{^[0-9a-zA-Z\-./]+$}, rest) do
          normalize!("dev-" <> String.slice(rest, 0..-5//1), constraint)
        else
          throw({:invalid_constraint, constraint})
        end
    end
  end

  # `@stability` lowers a non-equality bound to that stability; an unsuffixed `<` or `>=`
  # bound starts below the version's own pre-releases.
  defp basic_bound(version, op_string, rest, stability_modifier) do
    cond do
      op_string not in ["==", "="] and stability_modifier != nil and
          stability(version) == :stable ->
        version <> "-" <> stability_modifier

      op_string in ["<", ">="] and not Regex.match?(@modifier_tail, rest) and
          not String.starts_with?(rest, "dev-") ->
        version <> "-dev"

      true ->
        version
    end
  end

  defp operator(op) when op in ["=", "=="], do: :eq
  defp operator(op) when op in ["!=", "<>"], do: :ne
  defp operator("<"), do: :lt
  defp operator("<="), do: :le
  defp operator(">"), do: :gt
  defp operator(">="), do: :ge

  defp normalize!(version, constraint) do
    case normalize(version) do
      {:ok, normalized} -> normalized
      {:error, :invalid} -> throw({:invalid_constraint, constraint})
    end
  end

  # Composer's manipulateVersionString: segments after `position` are padded with 0,
  # the one at `position` is incremented.
  defp manipulate(groups, position, increment) do
    groups
    |> Enum.with_index(1)
    |> Enum.map_join(".", fn
      {_, i} when i > position -> "0"
      {value, ^position} when increment != 0 -> Integer.to_string(to_int(value) + increment)
      {value, _} -> value
    end)
  end

  defp to_int(""), do: 0
  defp to_int(value), do: String.to_integer(value)

  # ------------------------------------------------------------------
  # Matching and sorting
  # ------------------------------------------------------------------

  @doc """
  Whether `version` satisfies `constraint` (a parsed constraint or a constraint string).

  Returns `{:error, :invalid_version}` when `version` does not normalize and
  `{:error, {:invalid_constraint, input}}` when a constraint string does not parse --
  never a silent `false`.
  """
  @spec satisfies(String.t(), constraint() | String.t()) ::
          {:ok, boolean()} | {:error, :invalid_version | {:invalid_constraint, String.t()}}
  def satisfies(version, constraint) when is_binary(constraint) do
    with {:ok, parsed} <- parse_constraint(constraint), do: satisfies(version, parsed)
  end

  def satisfies(version, constraint) do
    case normalize(version) do
      {:ok, normalized} -> {:ok, matches?(constraint, normalized)}
      {:error, :invalid} -> {:error, :invalid_version}
    end
  end

  @doc "Like `satisfies/2`, for a version that is already normalized."
  @spec matches?(constraint(), String.t()) :: boolean()
  def matches?(:any, _version), do: true
  def matches?({:or, constraints}, version), do: Enum.any?(constraints, &matches?(&1, version))
  def matches?({:and, constraints}, version), do: Enum.all?(constraints, &matches?(&1, version))
  def matches?({:cmp, op, bound}, version), do: version_compare?(version, bound, op, false)

  # Composer's Constraint::versionCompare. A `dev-` branch only equals itself, and
  # outside sorting it is never above or below anything.
  defp version_compare?(a, b, op, compare_branches?) do
    case {String.starts_with?(a, "dev-"), String.starts_with?(b, "dev-")} do
      {false, false} -> op_holds?(compare(a, b), op)
      branches -> branch_compare?(a, b, op, compare_branches?, branches)
    end
  end

  defp branch_compare?(a, b, :ne, _compare_branches?, _branches), do: a != b
  defp branch_compare?(a, b, op, _compare_branches?, {true, true}), do: op == :eq and a == b
  defp branch_compare?(_a, _b, _op, false, _branches), do: false
  defp branch_compare?(a, b, op, true, _branches), do: op_holds?(compare(a, b), op)

  defp op_holds?(order, :eq), do: order == :eq
  defp op_holds?(order, :ne), do: order != :eq
  defp op_holds?(order, :lt), do: order == :lt
  defp op_holds?(order, :le), do: order != :gt
  defp op_holds?(order, :gt), do: order == :gt
  defp op_holds?(order, :ge), do: order != :lt

  @doc """
  Sorts version strings oldest first, as `Composer\\Semver\\Semver::sort/1`.

  Raises `ArgumentError` naming the first version that does not normalize: a caller
  sorting a mixed list has to decide what an unparseable entry means before asking.
  """
  @spec sort([String.t()]) :: [String.t()]
  def sort(versions) when is_list(versions) do
    versions
    |> Enum.map(fn version ->
      case normalize(version) do
        {:ok, normalized} -> {version, default_branch(normalized)}
        {:error, :invalid} -> raise ArgumentError, "not a version: #{inspect(version)}"
      end
    end)
    |> Enum.sort(fn {_, left}, {_, right} -> left == right or less_than?(left, right) end)
    |> Enum.map(&elem(&1, 0))
  end

  @doc "Newest first. See `sort/1`."
  @spec rsort([String.t()]) :: [String.t()]
  def rsort(versions), do: versions |> sort() |> Enum.reverse()

  defp default_branch(version) when version in ["dev-master", "dev-default", "dev-trunk"],
    do: "9999999-dev"

  defp default_branch(version), do: version

  # Comparator::lessThan, which compares with branches allowed.
  defp less_than?(a, b), do: version_compare?(a, b, :lt, true)

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  # PCRE drops trailing unmatched groups; Composer's code reads them as "". Pad so every
  # caller can pattern-match a fixed shape.
  defp run_padded(regex, string, size) do
    case Regex.run(regex, string) do
      nil -> nil
      match -> match ++ List.duplicate("", size - length(match))
    end
  end

  # PHP `ltrim($s, '.-')`: strips any run of `.` and `-`, not the literal string ".-".
  defp ltrim_dots_and_dashes(<<c, rest::binary>>) when c in [?., ?-],
    do: ltrim_dots_and_dashes(rest)

  defp ltrim_dots_and_dashes(string), do: string
end
