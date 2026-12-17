defmodule HomelabWeb.FlowComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import HomelabWeb.DesignComponents

  alias HomelabWeb.DaisyClasses

  @setup_steps ["Instance", "Authentication", "Infrastructure", "First space", "Done"]

  defp parse(html), do: LazyHTML.from_fragment(html)
  defp find(doc, selector), do: LazyHTML.query(doc, selector)
  defp count(doc, selector), do: doc |> find(selector) |> Enum.count()
  defp attrs(doc, selector, name), do: doc |> find(selector) |> LazyHTML.attribute(name)
  defp text(doc, selector), do: doc |> find(selector) |> LazyHTML.text() |> squish()
  defp texts(doc, selector), do: doc |> find(selector) |> Enum.map(&squish(LazyHTML.text(&1)))
  defp squish(text), do: text |> String.split() |> Enum.join(" ")
  defp classes(node), do: node |> LazyHTML.attribute("class") |> Enum.flat_map(&String.split/1)

  defp stepper_html(current, opts \\ []) do
    assigns = %{
      current: current,
      steps: @setup_steps,
      compact: Keyword.get(opts, :compact, false)
    }

    rendered_to_string(~H"""
    <.stepper id="s" label="Setup steps" steps={@steps} current={@current} compact={@compact} />
    """)
  end

  # Each step's state, in order: :done, :current or :waiting.
  defp step_states(doc) do
    doc
    |> find("#s > li.hl-stepper-step")
    |> Enum.map(fn step ->
      cond do
        LazyHTML.attribute(step, "aria-current") == ["step"] -> :current
        step |> LazyHTML.filter(".hl-stepper-done") |> Enum.count() == 1 -> :done
        true -> :waiting
      end
    end)
  end

  defp rule_states(doc) do
    doc
    |> find("#s > li.hl-stepper-rule")
    |> Enum.map(fn rule ->
      if rule |> LazyHTML.filter(".hl-stepper-done") |> Enum.count() == 1,
        do: :done,
        else: :waiting
    end)
  end

  describe "stepper" do
    test "is an ordered list named for the flow, with a rule between every two steps" do
      html = stepper_html(1)
      doc = parse(html)

      assert DaisyClasses.find(html) == []
      assert attrs(doc, "ol#s.hl-stepper", "aria-label") == ["Setup steps"]
      assert texts(doc, "#s .hl-stepper-step > .hl-stepper-label") == @setup_steps
      assert count(doc, "#s > li.hl-stepper-rule[aria-hidden=true]") == 4

      kinds = doc |> find("#s > li") |> Enum.map(&(&1 |> classes() |> List.first()))

      assert kinds == [
               "hl-stepper-step",
               "hl-stepper-rule",
               "hl-stepper-step",
               "hl-stepper-rule",
               "hl-stepper-step",
               "hl-stepper-rule",
               "hl-stepper-step",
               "hl-stepper-rule",
               "hl-stepper-step"
             ]
    end

    for current <- 1..5 do
      test "at step #{current}, earlier steps and their rules are done and later ones wait" do
        current = unquote(current)
        html = stepper_html(current)
        doc = parse(html)

        assert DaisyClasses.find(html) == []

        expected_steps =
          for n <- 1..5 do
            cond do
              n < current -> :done
              n == current -> :current
              true -> :waiting
            end
          end

        assert step_states(doc) == expected_steps
        assert count(doc, "#s [aria-current]") == 1

        assert rule_states(doc) ==
                 for(n <- 2..5, do: if(n - 1 < current, do: :done, else: :waiting))
      end
    end

    test "a done step's mark is a check; the current and waiting steps show their number" do
      doc = parse(stepper_html(3))

      assert count(doc, "#s .hl-stepper-done > .hl-stepper-mark > .hero-check") == 2
      assert count(doc, "#s .hl-stepper-mark > .hero-check") == 2
      assert text(doc, "#s [aria-current=step] > .hl-stepper-mark") == "3"

      assert texts(doc, "#s > li.hl-stepper-step:not(.hl-stepper-done) > .hl-stepper-mark") ==
               ~w(3 4 5)
    end

    test "compact adds its class; without it there is none" do
      compact = stepper_html(2, compact: true)
      labelled = stepper_html(2)

      assert DaisyClasses.find(compact) == []
      assert count(parse(compact), "ol#s.hl-stepper.hl-stepper-compact") == 1
      assert count(parse(labelled), "ol#s.hl-stepper") == 1
      assert count(parse(labelled), "#s.hl-stepper-compact") == 0
    end

    test "fails loudly when current is not one of its steps" do
      for current <- [0, 6] do
        assert_raise ArgumentError, ~r/current #{current} is not one of its 5 steps/, fn ->
          stepper_html(current)
        end
      end
    end
  end

  describe "auth_page" do
    test "card: the brand, then one card holding the title, subtitle and body" do
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <.auth_page id="bg" variant="card">
          <:title subtitle="Emergency access for when OIDC is unavailable.">
            Break-glass sign in
          </:title>
          <label class="hl-field">Break-glass token<input id="bg-token" class="hl-input" /></label>
          <button id="bg-submit" type="submit" class="hl-btn hl-btn-primary">Sign in</button>
        </.auth_page>
        """)

      doc = parse(html)

      assert DaisyClasses.find(html) == []
      assert count(doc, "div#bg.hl-auth") == 1
      assert count(doc, "#bg > .hl-auth-brand > svg.hl-mark") == 1
      assert texts(doc, "#bg > .hl-auth-brand > span") == ["Homelab-in-a-box"]

      assert attrs(doc, "#bg > section.hl-card.hl-auth-card", "aria-labelledby") == ["bg-title"]

      assert text(doc, ".hl-auth-card > .hl-auth-body > .hl-auth-title > h1#bg-title") ==
               "Break-glass sign in"

      assert text(doc, ".hl-auth-body > .hl-auth-title > p") ==
               "Emergency access for when OIDC is unavailable."

      assert count(doc, ".hl-auth-card > .hl-auth-body > label > #bg-token") == 1
      assert count(doc, ".hl-auth-card > .hl-auth-body > #bg-submit") == 1
      assert count(doc, "#bg .hl-auth-flow") == 0
      assert count(doc, "#bg .hl-auth-actions") == 0
    end

    test "flow: the brand with its context, then the stepper, title, body and actions" do
      assigns = %{steps: @setup_steps}

      html =
        rendered_to_string(~H"""
        <.auth_page id="setup" variant="flow" context="Initial setup">
          <:stepper>
            <.stepper id="setup-steps" label="Setup steps" steps={@steps} current={1} compact />
          </:stepper>
          <:title>Configure your Homelab instance</:title>
          <section id="setup-card" class="hl-card">
            <div class="hl-auth-body">fields</div>
          </section>
          <:actions>
            <button id="setup-next" type="submit" class="hl-btn hl-btn-primary">Next</button>
          </:actions>
        </.auth_page>
        """)

      doc = parse(html)

      assert DaisyClasses.find(html) == []
      assert count(doc, "div#setup.hl-auth") == 1
      assert count(doc, "#setup > .hl-auth-brand > svg.hl-mark") == 1
      assert texts(doc, "#setup > .hl-auth-brand > span") == ["Homelab-in-a-box", "Initial setup"]
      assert count(doc, "#setup > .hl-auth-brand > span.hl-subtle") == 1

      children = doc |> find("#setup > .hl-auth-flow > *") |> Enum.map(&classes/1)

      assert children == [
               ["hl-stepper", "hl-stepper-compact"],
               ["hl-auth-title"],
               ["hl-card"],
               ["hl-auth-actions"]
             ]

      assert count(doc, ".hl-auth-flow > ol#setup-steps") == 1

      assert text(doc, ".hl-auth-flow > .hl-auth-title > h1#setup-title") ==
               "Configure your Homelab instance"

      assert count(doc, ".hl-auth-title > p") == 0
      assert count(doc, ".hl-auth-flow > #setup-card") == 1
      assert count(doc, ".hl-auth-flow > .hl-auth-actions > #setup-next") == 1
      assert count(doc, "#setup .hl-auth-card") == 0
    end

    test "without a context the brand is the mark and the name; without actions there is no bar" do
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <.auth_page id="done" variant="flow">
          <:title>You're all set</:title>
          <div id="done-summary" class="hl-kv">summary</div>
        </.auth_page>
        """)

      doc = parse(html)

      assert DaisyClasses.find(html) == []
      assert texts(doc, "#done > .hl-auth-brand > span") == ["Homelab-in-a-box"]
      assert count(doc, "#done .hl-subtle") == 0
      assert count(doc, "#done .hl-auth-actions") == 0
      assert count(doc, "#done .hl-stepper") == 0
      assert count(doc, ".hl-auth-flow > #done-summary") == 1
    end

    test "a card fails loudly when given a stepper or actions" do
      assigns = %{}

      assert_raise ArgumentError, ~r/auth_page bg: a card has no stepper or actions/, fn ->
        rendered_to_string(~H"""
        <.auth_page id="bg" variant="card">
          <:title>Break-glass sign in</:title>
          body
          <:actions><button class="hl-btn">Sign in</button></:actions>
        </.auth_page>
        """)
      end

      assert_raise ArgumentError, ~r/auth_page bg: a card has no stepper or actions/, fn ->
        rendered_to_string(~H"""
        <.auth_page id="bg" variant="card">
          <:stepper><.stepper label="Steps" steps={["One"]} current={1} /></:stepper>
          <:title>Break-glass sign in</:title>
          body
        </.auth_page>
        """)
      end
    end
  end
end
