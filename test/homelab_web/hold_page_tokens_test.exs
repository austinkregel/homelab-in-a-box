defmodule HomelabWeb.HoldPageTokensTest do
  @moduledoc """
  The hold page's colours and type are the design system's tokens. It cannot load
  app.css (a held host answers every path, `/assets/css/app.css` included, with the hold
  page; see `HoldingPageTest`), so it carries copies of the token values it uses. These
  tests fail when a copy drifts from app.css, and when the page uses a colour that is
  not a token.
  """
  use ExUnit.Case, async: true

  alias HomelabWeb.HoldPage

  @app_css Path.expand("../../assets/css/app.css", __DIR__)

  @states HoldPage.transient_states() ++
            [:retired, :unknown, :control_plane] ++ Map.values(HoldPage.codes())

  # A colour written as a value rather than read from a token: hex, a colour function, or
  # a named colour. `transparent` and `currentColor` are not colours of their own.
  @colour_literal ~r/#[0-9a-fA-F]{3,8}\b|\b(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch|color|color-mix)\(|\b(?:white|black|red|green|blue|gray|grey)\b/

  test "every colour on every page is a design token" do
    for state <- @states do
      css = state |> HoldPage.render_html("app.example.com") |> style() |> drop_token_copies()

      refute css =~ @colour_literal,
             "#{state}: #{inspect(Regex.run(@colour_literal, css))} is not a token"
    end
  end

  test "the type is the design system's font tokens" do
    for state <- @states do
      css = state |> HoldPage.render_html("app.example.com") |> style() |> drop_token_copies()

      refute css =~ ~r/ui-sans-serif|system-ui|ui-monospace|Helvetica|Arial/,
             "#{state} names a font instead of var(--font-sans) or var(--font-mono)"
    end
  end

  describe "the token copies" do
    setup do
      css = File.read!(@app_css)
      {:ok, light: block(css, ":root {"), dark: block(css, "[data-theme=dark] {")}
    end

    test "the light values are app.css's :root values", %{light: light} do
      for {name, value} <- HoldPage.design_tokens().light do
        assert Map.fetch(light, name) == {:ok, value},
               "--#{name} is #{inspect(value)} here and #{inspect(light[name])} in app.css"
      end
    end

    test "the dark values are app.css's dark values", %{dark: dark} do
      for {name, value} <- HoldPage.design_tokens().dark do
        assert Map.fetch(dark, name) == {:ok, value},
               "dark --#{name} is #{inspect(value)} here and #{inspect(dark[name])} in app.css"
      end
    end

    # A token app.css changes for dark that the page copies only for light would leave
    # the dark page wearing a light value.
    test "every token app.css switches for dark is switched here too", %{dark: dark} do
      tokens = HoldPage.design_tokens()
      copied_dark = Map.new(tokens.dark)

      for {name, _} <- tokens.light, Map.has_key?(dark, name) do
        assert Map.has_key?(copied_dark, name), "--#{name} changes in dark but is not copied"
      end
    end

    test "every token the page reads is copied" do
      tokens = HoldPage.design_tokens()
      copied = MapSet.new(tokens.light, &elem(&1, 0))

      for state <- @states do
        used =
          ~r/var\(--([a-z0-9-]+)/
          |> Regex.scan(HoldPage.render_html(state, "app.example.com"))
          |> Enum.map(&Enum.at(&1, 1))
          |> Enum.reject(&String.starts_with?(&1, "accent"))

        for name <- used, do: assert(name in copied, "#{state} reads --#{name}, never declared")
      end
    end
  end

  defp style(html) do
    [_, css] = Regex.run(~r/<style>(.*)<\/style>/s, html)
    css
  end

  defp drop_token_copies(css) do
    names = Enum.map_join(HoldPage.design_tokens().light, "|", &elem(&1, 0))
    Regex.replace(~r/--(?:#{names}):[^;}]*[;}]/, css, "")
  end

  # The custom properties of the first block that opens with `opener`, as name => value.
  defp block(css, opener) do
    [_, rest] = String.split(css, opener, parts: 2)
    [body | _] = String.split(rest, ~r/^}/m, parts: 2)

    ~r/--([a-z0-9-]+):\s*([^;]+);/
    |> Regex.scan(Regex.replace(~r{/\*.*?\*/}s, body, ""))
    |> Map.new(fn [_, name, value] -> {name, String.trim(value)} end)
  end
end
