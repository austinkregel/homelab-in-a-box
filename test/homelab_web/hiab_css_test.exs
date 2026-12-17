defmodule HomelabWeb.HiabCssTest do
  @moduledoc """
  Rules in the design system's stylesheet that are about which colour wins, read from
  `assets/css/hiab.css` itself.
  """
  use ExUnit.Case, async: true

  @hiab_css Path.expand("../../assets/css/hiab.css", __DIR__)

  # The surfaces the design system lays content on: the rail and wells, the page, and
  # cards. A track drawn in one of them disappears on that surface.
  @surfaces ~w[var(--base-100) var(--base-200) var(--base-300)]

  test "a progress track is drawn in a colour that is not a surface" do
    track = winning(rules(), ~w(hl-progress), [], "background")

    assert track, "no rule gives .hl-progress a background"
    refute track in @surfaces, ".hl-progress's track is #{track}, a surface it can sit on"
  end

  test "a gauge track is drawn in a colour that is not a surface" do
    track = winning(rules(), ~w(hl-gauge), [], "background")

    assert track, "no rule gives .hl-gauge a background"
    refute track in @surfaces, ".hl-gauge's track is #{track}, a surface it can sit on"
  end

  # A choice button marks the pressed option with hl-primary (`choices/1` in
  # deployment_settings.ex and the other segmented choices). Hovering it must not take
  # that away, or the pressed option looks unpressed under the pointer.
  test "a pressed choice button keeps its pressed colours on hover" do
    classes = ~w(hl-btn hl-btn-sm hl-btn-secondary hl-primary)

    for property <- ~w(background color) do
      at_rest = winning(rules(), classes, [], property)
      hovered = winning(rules(), classes, ["hover"], property)

      assert at_rest == primary(property)

      assert hovered == at_rest,
             "on hover #{property} becomes #{hovered}, not the pressed #{at_rest}"
    end
  end

  defp primary("background"), do: "var(--primary-soft)"
  defp primary("color"), do: "var(--primary-text)"

  # The value of `property` that wins on an element carrying `classes` in the `states`
  # pseudo-classes: the highest specificity among matching rules, the later on a tie.
  # Only compound selectors of classes and pseudo-classes are considered, which is every
  # selector that can match an `hl-btn` or `hl-progress` element on its own.
  defp winning(rules, classes, states, property) do
    candidates =
      for {{selectors, decls}, index} <- Enum.with_index(rules),
          Map.has_key?(decls, property),
          selector <- selectors,
          spec = match(selector, classes, states),
          do: {spec, index, Map.fetch!(decls, property)}

    case Enum.max_by(candidates, fn {spec, index, _} -> {spec, index} end, fn -> nil end) do
      nil -> nil
      {_, _, value} -> value
    end
  end

  # Specificity of a compound selector that matches, or nil.
  defp match(selector, classes, states) do
    if Regex.match?(~r/^(?:\.[a-z0-9-]+|:[a-z-]+)+$/, selector) do
      wanted = Regex.scan(~r/\.([a-z0-9-]+)/, selector) |> Enum.map(&Enum.at(&1, 1))
      pseudos = Regex.scan(~r/:([a-z-]+)/, selector) |> Enum.map(&Enum.at(&1, 1))

      if Enum.all?(wanted, &(&1 in classes)) and Enum.all?(pseudos, &(&1 in states)),
        do: length(wanted) + length(pseudos)
    end
  end

  # Every rule as {selectors, %{property => value}}, with `background` standing for
  # either spelling of the background colour.
  defp rules do
    css = Regex.replace(~r{/\*.*?\*/}s, File.read!(@hiab_css), "")

    ~r/([^{}@]+)\{([^{}]*)\}/
    |> Regex.scan(css)
    |> Enum.map(fn [_, selectors, body] ->
      selectors = selectors |> String.split(",") |> Enum.map(&String.trim/1)
      decls = body |> String.split(";", trim: true) |> Enum.flat_map(&declaration/1) |> Map.new()
      {selectors, decls}
    end)
  end

  defp declaration(decl) do
    case String.split(decl, ":", parts: 2) do
      [prop, value] -> [{normalise(String.trim(prop)), String.trim(value)}]
      _ -> []
    end
  end

  defp normalise("background-color"), do: "background"
  defp normalise(prop), do: prop
end
