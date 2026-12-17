defmodule HomelabWeb.DaisyClasses do
  @moduledoc ~S"""
  Finds daisyUI in rendered HTML, so a test can assert that a component or page uses none.

  `find/1` returns every `class` token that is a daisyUI class (`btn`, `table-zebra`,
  `toast-end`) or a Tailwind utility on a daisyUI colour name (`text-base-content/70`,
  `bg-neutral`, `border-accent`, `text-info-content`), with any variants it carries
  (`hover:text-base-content/70`). An empty list means the HTML has no daisyUI.

  The daisyUI colour names are `base-content`, `secondary`, `accent`, `neutral` and every
  `*-content` except `primary-content`, which is a design-system token. `base-100`,
  `base-200`, `base-300`, `primary`, `success`, `warning`, `error` and `info` are tokens too,
  so `bg-base-200` and `text-error` are not reported.

  Only whole class tokens are compared, so the word "label" in text, an `id`, or an `hl-`
  class such as `hl-btn-secondary` never counts.

  ## The class list

  `@classes` is every class name the daisyUI 5.0.35 plugin registers, taken from the
  selectors it hands Tailwind's `addComponents` and `addUtilities`. It was generated from
  `assets/vendor/daisyui.js` with this command, run from the repository root:

      node -e 'const d = require(require("path").resolve(process.argv[1])); const n = new Set(); const walk = (o) => { for (const [k, v] of Object.entries(o)) { if (!k.startsWith("@") && !k.startsWith("--")) for (const m of k.matchAll(/\.(-?[A-Za-z_][A-Za-z0-9_-]*)/g)) n.add(m[1]); if (v && typeof v === "object") walk(v); } }; d.default({ logs: false, themes: false }).handler({ addBase() {}, addComponents: walk, addUtilities: walk }); console.log([...n].sort().join("\n"));' assets/vendor/daisyui.js

  The list is kept here rather than read from the vendor file, so it still works once
  daisyUI is removed from the app.
  """

  @classes MapSet.new(~w(
    alert alert-dash alert-error alert-horizontal alert-info alert-outline alert-soft
    alert-success alert-vertical alert-warning avatar avatar-group avatar-offline avatar-online
    avatar-placeholder badge badge-accent badge-dash badge-error badge-ghost badge-info badge-lg
    badge-md badge-neutral badge-outline badge-primary badge-secondary badge-sm badge-soft
    badge-success badge-warning badge-xl badge-xs breadcrumbs btn btn-accent btn-active
    btn-block btn-circle btn-dash btn-disabled btn-error btn-ghost btn-info btn-lg btn-link
    btn-md btn-neutral btn-outline btn-primary btn-secondary btn-sm btn-soft btn-square
    btn-success btn-warning btn-wide btn-xl btn-xs cally card card-actions card-body card-border
    card-dash card-lg card-md card-side card-sm card-title card-xl card-xs carousel
    carousel-center carousel-end carousel-horizontal carousel-item carousel-start
    carousel-vertical chat chat-bubble chat-bubble-accent chat-bubble-error chat-bubble-info
    chat-bubble-neutral chat-bubble-primary chat-bubble-secondary chat-bubble-success
    chat-bubble-warning chat-end chat-footer chat-header chat-image chat-start checkbox
    checkbox-accent checkbox-error checkbox-info checkbox-lg checkbox-md checkbox-neutral
    checkbox-primary checkbox-secondary checkbox-sm checkbox-success checkbox-warning
    checkbox-xl checkbox-xs collapse collapse-arrow collapse-close collapse-content
    collapse-open collapse-plus collapse-title countdown diff diff-item-1 diff-item-2
    diff-resizer disabled divider divider-accent divider-end divider-error divider-horizontal
    divider-info divider-neutral divider-primary divider-secondary divider-start divider-success
    divider-vertical divider-warning dock dock-active dock-label dock-lg dock-md dock-sm dock-xl
    dock-xs drawer drawer-button drawer-content drawer-end drawer-open drawer-overlay
    drawer-side drawer-toggle dropdown dropdown-bottom dropdown-center dropdown-content
    dropdown-end dropdown-hover dropdown-left dropdown-open dropdown-right dropdown-start
    dropdown-top fieldset fieldset-label fieldset-legend file-input file-input-accent
    file-input-error file-input-ghost file-input-info file-input-lg file-input-md
    file-input-neutral file-input-primary file-input-secondary file-input-sm file-input-success
    file-input-warning file-input-xl file-input-xs filter filter-reset floating-label footer
    footer-center footer-horizontal footer-title footer-vertical glass has-event hero
    hero-content hero-overlay image-full indicator indicator-bottom indicator-center
    indicator-end indicator-item indicator-middle indicator-start indicator-top input
    input-accent input-error input-ghost input-info input-lg input-md input-neutral
    input-primary input-secondary input-sm input-success input-warning input-xl input-xs
    is-bound is-disabled is-endrange is-hidden is-inrange is-outside-current-month is-selected
    is-selection-disabled is-startrange is-today join join-horizontal join-item join-vertical
    kbd kbd-lg kbd-md kbd-sm kbd-xl kbd-xs label link link-accent link-error link-hover
    link-info link-neutral link-primary link-secondary link-success link-warning list
    list-col-grow list-col-wrap list-row loading loading-ball loading-bars loading-dots
    loading-infinity loading-lg loading-md loading-ring loading-sm loading-spinner loading-xl
    loading-xs mask mask-circle mask-decagon mask-diamond mask-half-1 mask-half-2 mask-heart
    mask-hexagon mask-hexagon-2 mask-pentagon mask-squircle mask-star mask-star-2 mask-triangle
    mask-triangle-2 mask-triangle-3 mask-triangle-4 menu menu-active menu-disabled menu-dropdown
    menu-dropdown-show menu-dropdown-toggle menu-focus menu-horizontal menu-lg menu-md menu-sm
    menu-title menu-vertical menu-xl menu-xs mockup-browser mockup-browser-toolbar mockup-code
    mockup-phone mockup-phone-camera mockup-phone-display mockup-window modal modal-action
    modal-backdrop modal-bottom modal-box modal-end modal-middle modal-open modal-start
    modal-toggle modal-top navbar navbar-center navbar-end navbar-start pick-whole-week
    pika-button pika-label pika-lendar pika-next pika-prev pika-row pika-select pika-single
    pika-table pika-title pika-week progress progress-accent progress-error progress-info
    progress-neutral progress-primary progress-secondary progress-success progress-warning prose
    radial-progress radio radio-accent radio-error radio-info radio-lg radio-md radio-neutral
    radio-primary radio-secondary radio-sm radio-success radio-warning radio-xl radio-xs range
    range-accent range-error range-info range-lg range-md range-neutral range-primary
    range-secondary range-sm range-success range-warning range-xl range-xs rating rating-half
    rating-hidden rating-lg rating-md rating-sm rating-xl rating-xs rdp-button_next
    rdp-button_previous rdp-caption_label rdp-chevron rdp-day rdp-day_button rdp-disabled
    rdp-dropdown rdp-dropdown_root rdp-dropdowns rdp-focusable rdp-footer rdp-hidden
    rdp-month_caption rdp-month_grid rdp-months rdp-nav rdp-outside rdp-range_end
    rdp-range_middle rdp-range_start rdp-selected rdp-today rdp-week_number rdp-weekday
    react-day-picker rounded-b-box rounded-b-field rounded-b-selector rounded-bl-box
    rounded-bl-field rounded-bl-selector rounded-box rounded-br-box rounded-br-field
    rounded-br-selector rounded-field rounded-l-box rounded-l-field rounded-l-selector
    rounded-r-box rounded-r-field rounded-r-selector rounded-selector rounded-t-box
    rounded-t-field rounded-t-selector rounded-tl-box rounded-tl-field rounded-tl-selector
    rounded-tr-box rounded-tr-field rounded-tr-selector row-hover select select-accent
    select-error select-ghost select-info select-lg select-md select-neutral select-primary
    select-secondary select-sm select-success select-warning select-xl select-xs skeleton stack
    stack-bottom stack-end stack-start stack-top stat stat-actions stat-desc stat-figure
    stat-title stat-value stats stats-horizontal stats-vertical status status-accent
    status-error status-info status-lg status-md status-neutral status-primary status-secondary
    status-sm status-success status-warning status-xl status-xs step step-accent step-error
    step-icon step-info step-neutral step-primary step-secondary step-success step-warning steps
    steps-horizontal steps-vertical swap swap-active swap-flip swap-indeterminate swap-off
    swap-on swap-rotate tab tab-active tab-content tab-disabled table table-lg table-md
    table-pin-cols table-pin-rows table-sm table-xl table-xs table-zebra tabs tabs-border
    tabs-bottom tabs-box tabs-lg tabs-lift tabs-md tabs-sm tabs-top tabs-xl tabs-xs textarea
    textarea-accent textarea-error textarea-ghost textarea-info textarea-lg textarea-md
    textarea-neutral textarea-primary textarea-secondary textarea-sm textarea-success
    textarea-warning textarea-xl textarea-xs timeline timeline-box timeline-compact timeline-end
    timeline-horizontal timeline-middle timeline-snap-icon timeline-start timeline-vertical
    toast toast-bottom toast-center toast-end toast-middle toast-start toast-top toggle
    toggle-accent toggle-error toggle-info toggle-lg toggle-md toggle-neutral toggle-primary
    toggle-secondary toggle-sm toggle-success toggle-warning toggle-xl toggle-xs tooltip
    tooltip-accent tooltip-bottom tooltip-content tooltip-error tooltip-info tooltip-left
    tooltip-open tooltip-primary tooltip-right tooltip-secondary tooltip-success tooltip-top
    tooltip-warning validator validator-hint
  ))

  @colour_names ~w(base-content secondary accent neutral)

  @doc "Every daisyUI 5.0.35 class name."
  def classes, do: @classes

  @doc """
  The daisyUI class tokens in `html`, in the order they first appear, each listed once.
  """
  def find(html) when is_binary(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[class]")
    |> LazyHTML.attribute("class")
    |> Enum.flat_map(&String.split/1)
    |> Enum.filter(&daisy?/1)
    |> Enum.uniq()
  end

  @doc """
  Whether one class token is a daisyUI class or a utility on a daisyUI colour name.
  """
  def daisy?("hl-" <> _), do: false

  def daisy?(token) do
    utility = token |> strip_variants() |> String.trim("!") |> String.trim_leading("-")
    name = strip_opacity(utility)

    MapSet.member?(@classes, utility) or colour_utility?(name) or colour_variable?(utility)
  end

  # `text-base-content`, `bg-neutral`, `border-info-content`: the utility ends in a daisyUI
  # colour name.
  defp colour_utility?(name) do
    Enum.any?(@colour_names, &String.ends_with?(name, "-" <> &1)) or
      (String.ends_with?(name, "-content") and not String.ends_with?(name, "-primary-content") and
         Regex.match?(~r/-[a-z0-9]+-content$/, name))
  end

  # An arbitrary value that reads a daisyUI colour variable, such as
  # `bg-[var(--color-base-content)]`.
  defp colour_variable?(utility) do
    Regex.scan(~r/--color-([a-z0-9-]+)/, utility)
    |> Enum.any?(fn [_, colour] -> daisy_colour?(colour) end)
  end

  defp daisy_colour?("primary-content"), do: false
  defp daisy_colour?(colour) when colour in @colour_names, do: true
  defp daisy_colour?(colour), do: String.ends_with?(colour, "-content")

  # Drops `hover:`, `md:`, `[&>svg]:` and the like: everything up to the last colon that is
  # not inside brackets.
  defp strip_variants(token) do
    case last_top_level(token, ?:) do
      nil -> token
      index -> binary_part(token, index + 1, byte_size(token) - index - 1)
    end
  end

  # Drops an opacity modifier such as `/70` or `/[0.06]`.
  defp strip_opacity(utility) do
    case last_top_level(utility, ?/) do
      nil -> utility
      index -> binary_part(utility, 0, index)
    end
  end

  defp last_top_level(string, char) do
    {_depth, found} =
      string
      |> :binary.bin_to_list()
      |> Enum.with_index()
      |> Enum.reduce({0, nil}, fn
        {?[, _i}, {depth, found} -> {depth + 1, found}
        {?], _i}, {depth, found} -> {depth - 1, found}
        {^char, i}, {0, _found} -> {0, i}
        _other, acc -> acc
      end)

    found
  end
end
