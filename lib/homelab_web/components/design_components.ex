defmodule HomelabWeb.DesignComponents do
  @moduledoc """
  Function components of the HIAB design system.

  Each component renders the markup of one design-system component with its `hl-` classes
  (`assets/css/hiab.css`), so a page built from them matches the approved mockups. They are
  imported into every LiveView and HTML module through `HomelabWeb.html_helpers/0`.

  Tones are strings. A status pill takes `success`, `info`, `warning`, `error` or `neutral`;
  an inline state and a list row's status take `success`, `info`, `warning`, `error` or
  `subtle` (a list row also takes `faint`, drawn as an empty ring). The word always carries
  the meaning; the tone only colours it.

  Icons are Heroicons names, as `<.icon>` takes them (`"hero-cube"`, `"hero-check-circle-mini"`).
  """
  use Phoenix.Component

  import HomelabWeb.CoreComponents, only: [icon: 1]

  alias Phoenix.LiveView.JS

  @state_tones ~w(success info warning error subtle)
  @item_tones ~w(success info warning error subtle faint)

  # ---------------------------------------------------------------------------
  # Page frame
  # ---------------------------------------------------------------------------

  @doc """
  The row that opens a page: the title and its facts on the left, the page's actions on the right.

  Facts are values that frame the page (counts, the running release, where backups go), never a
  description of the page. At most one primary action, and only that one is lifted
  (`hl-btn hl-btn-primary hl-btn-lifted`).

  ## Examples

      <.page_header id="apps-header" title="Apps">
        <:fact>30 apps in 7 spaces</:fact>
        <:fact><.state tone="success">27 running</.state></:fact>
        <:fact class="hl-mono">lscr.io/linuxserver/plex:1.42.2</:fact>
        <:actions>
          <.link navigate={~p"/deploy/new"} class="hl-btn hl-btn-primary hl-btn-lifted">
            <.icon name="hero-plus" class="hl-icon size-4" />Deploy app
          </.link>
        </:actions>
      </.page_header>
  """
  attr :id, :string, default: nil
  attr :title, :string, required: true, doc: "the page title, the h1"
  attr :rest, :global

  slot :fact, doc: "one fact each, shown in a row under the title" do
    attr :class, :any, doc: "classes for the fact's span, such as `hl-mono` for a machine value"
  end

  slot :actions, doc: "buttons and the search box, on the right"

  def page_header(assigns) do
    ~H"""
    <header id={@id} class="hl-header" {@rest}>
      <div>
        <h1>{@title}</h1>
        <div :if={@fact != []} class="hl-header-facts">
          <span :for={fact <- @fact} class={fact[:class]}>{render_slot(fact)}</span>
        </div>
      </div>
      <div :if={@actions != []} class="hl-header-actions">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc """
  The bar above an object's pages: crumbs from the section to the object, its state, then the
  tabs for its pages.

  The object's name is the last crumb (`title`); its status pill follows it. Every tab is a
  `<.link>`, so each takes `navigate`, `patch` or `href`. The current tab carries
  `aria-current="page"`. Render it in the `context` slot of `Layouts.app`, which places it
  above the page column.

  A crumb is a `<.link>` too, unless its `navigate`, `patch` or `href` is `false` or `nil`:
  then it is the same words as plain text, for a viewer who may not open that page. A crumb
  must give one of the three, so a misspelt one raises instead of quietly losing its link.

  ## Examples

      <.context_bar id="deployment-context" title="linuxserver/plex">
        <:crumb navigate={~p"/apps"}>Apps</:crumb>
        <:crumb navigate={@admin? && ~p"/spaces/\#{@space.id}"}>Media</:crumb>
        <:status><.pill tone="success">Running</.pill></:status>
        <:tab patch={~p"/deployments/\#{@id}"} current={@tab == "overview"}>Overview</:tab>
        <:tab patch={~p"/deployments/\#{@id}?tab=logs"} current={@tab == "logs"}>Logs</:tab>
      </.context_bar>
  """
  attr :id, :string, default: nil
  attr :title, :string, required: true, doc: "the object's name, the last crumb"
  attr :label, :string, default: nil, doc: "accessible name of the tab bar; defaults to `title`"

  slot :crumb,
    validate_attrs: false,
    doc:
      "a step from the section down to the object, in order; takes `navigate`, `patch` or " <>
        "`href` (`false` or `nil` for text that is not a link) and any other link attribute"

  slot :status, doc: "the object's status pill, after its name"

  slot :tab,
    validate_attrs: false,
    doc:
      "one page of the object; takes `navigate`, `patch` or `href`, `current` (boolean) " <>
        "and any other link attribute such as `id`"

  def context_bar(assigns) do
    ~H"""
    <div id={@id} class="hl-context">
      <div class="hl-crumbs">
        <%= for crumb <- @crumb do %>
          <%= if crumb_link?(crumb) do %>
            <.link {assigns_to_attributes(crumb)}>{render_slot(crumb)}</.link>
          <% else %>
            <span {assigns_to_attributes(crumb, crumb_destinations())}>{render_slot(crumb)}</span>
          <% end %>
          <span class="hl-crumb-sep">/</span>
        <% end %>
        <strong>{@title}</strong>
        {render_slot(@status)}
      </div>
      <nav :if={@tab != []} class="hl-pagetabs" aria-label={@label || @title}>
        <.link
          :for={tab <- @tab}
          class="hl-pagetab"
          aria-current={tab[:current] && "page"}
          {assigns_to_attributes(tab, [:current])}
        >
          {render_slot(tab)}
        </.link>
      </nav>
    </div>
    """
  end

  defp crumb_destinations, do: [:navigate, :patch, :href]

  defp crumb_link?(crumb) do
    case Map.take(crumb, crumb_destinations()) do
      destinations when map_size(destinations) == 0 ->
        raise ArgumentError,
              "a context_bar crumb needs navigate, patch or href (false or nil for text)"

      destinations ->
        Enum.any?(destinations, fn {_attr, to} -> to not in [nil, false] end)
    end
  end

  @doc """
  The title above a card or list, in sentence case, with an optional action on its right.

  An action for the whole list (New, All 130) goes in `actions` as a small button
  (`hl-btn hl-btn-sm`) or a subtle link; it does not make the heading taller.

  ## Examples

      <.section_heading id="history-heading" title="History">
        <:actions><.link navigate={~p"/activity"} class="hl-subtle">All 130</.link></:actions>
      </.section_heading>
  """
  attr :id, :string, default: nil
  attr :title, :string, required: true
  attr :rest, :global
  slot :actions

  def section_heading(assigns) do
    ~H"""
    <div id={@id} class="hl-heading" {@rest}>
      <h2>{@title}</h2>
      {render_slot(@actions)}
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Lists
  # ---------------------------------------------------------------------------

  @doc """
  One card of identical rows: `list_head` to open a group, then `list_item` rows.

  Use it for records you scan and act on (releases, backup runs, activity, apps); use
  `table_well` when values are compared across columns. Pass `phx-update="stream"` to stream
  the rows; each row then needs its stream id.

  ## Examples

      <.item_list id="releases">
        <.list_item :for={r <- @releases} id={"release-\#{r.id}"} tone="success" status="Succeeded">
          <:title>{r.title}</:title>
        </.list_item>
      </.item_list>
  """
  attr :id, :string, default: nil
  attr :rest, :global, doc: "such as `phx-update`"
  slot :inner_block, required: true

  def item_list(assigns) do
    ~H"""
    <div id={@id} class="hl-list" {@rest}>{render_slot(@inner_block)}</div>
    """
  end

  @doc """
  The band that opens a group of rows inside an `item_list`, such as the apps of one space.

  ## Examples

      <.list_head id="space-7-head" icon="hero-folder" title="Media" sub="9 apps"
        navigate={~p"/spaces/7"}>
        <:actions>
          <.overflow_menu id="space-7-menu" label="Actions for Media">...</.overflow_menu>
        </:actions>
      </.list_head>
  """
  attr :id, :string, default: nil
  attr :title, :string, required: true
  attr :sub, :string, default: nil, doc: "a count or fact after the title, such as \"3 apps\""
  attr :icon, :string, default: nil, doc: "a 16px icon before the title"
  attr :navigate, :string, default: nil, doc: "makes the title a link"
  slot :actions, doc: "usually an `overflow_menu`"

  def list_head(assigns) do
    ~H"""
    <div id={@id} class="hl-list-head">
      <div class="hl-row">
        <.icon :if={@icon} name={@icon} class="hl-icon size-4" />
        <b :if={is_nil(@navigate)} class="font-semibold">{@title}</b>
        <.link :if={@navigate} navigate={@navigate} class="font-semibold">{@title}</.link>
        <span :if={@sub} class="hl-subtle">{@sub}</span>
      </div>
      {render_slot(@actions)}
    </div>
    """
  end

  @doc """
  One row of an `item_list`: status, identifier, title and sub-line, a mono value, details on
  the right, then the actions behind ⋯.

  The status is an icon tinted by `tone` and labelled by `status`, the state word, which is
  required with a tone. `success`, `error` and `warning` have their own icons; `faint` draws an
  empty ring (Stopped, Suspended); `info` and `subtle` need `status_icon`. A failed row says
  why in its `sub`.

  ## Examples

      <.list_item id="release-130" tone="success" status="Succeeded" ident="#130">
        <:title>Image update: linuxserver/plex 1.42.1 → 1.42.2</:title>
        <:sub>Pulled as sha256:4c1e…9a07 · 1 min 12 s</:sub>
        <:meta>Dec 12, 04:31 by <b>Admin</b></:meta>
        <:actions>
          <.overflow_menu id="release-130-menu" label="Actions for release #130">...</.overflow_menu>
        </:actions>
      </.list_item>

      <.list_item id="app-synapse" tone="error" status="Unhealthy">
        <:title><.link navigate={~p"/deployments/12"}>synapse</.link></:title>
        <:sub>Unhealthy since 03:12 · restarted 3 times</:sub>
        <:mono>matrixdotorg/synapse:v1.120.2</:mono>
        <:meta width="220px">Released Dec 14</:meta>
      </.list_item>
  """
  attr :id, :string, default: nil
  attr :tone, :string, default: nil, values: [nil | @item_tones], doc: "colours the status icon"
  attr :status, :string, default: nil, doc: "the state word; the status icon's accessible name"

  attr :status_icon, :string,
    default: nil,
    doc: "overrides the tone's icon; required for `info` and `subtle`"

  attr :busy, :boolean, default: false, doc: "turns the status icon, while something goes on"
  attr :ident, :string, default: nil, doc: "a short mono identifier, such as a release number"
  attr :rest, :global

  slot :title, required: true
  slot :sub, doc: "one line under the title"

  slot :mono, doc: "a machine value in its own column, such as an image" do
    attr :width, :string, doc: "the column's CSS width; 300px when not given"
  end

  slot :meta, doc: "details on the right: who, when, how long" do
    attr :width, :string, doc: "a fixed CSS width, so the column lines up across rows"
  end

  slot :actions, doc: "the row's `overflow_menu`"

  def list_item(assigns) do
    if assigns.tone && is_nil(assigns.status) do
      raise ArgumentError, "list_item with tone #{inspect(assigns.tone)} needs its status word"
    end

    assigns = assign(assigns, :status_glyph, status_glyph(assigns.tone, assigns.status_icon))

    ~H"""
    <div id={@id} class="hl-item" {@rest}>
      <span
        :if={@tone}
        class={["hl-item-status", "hl-ink-#{@tone}"]}
        role="img"
        aria-label={@status}
      >
        <span :if={@status_glyph == :ring} class="size-[10px] rounded-full border-2 border-current">
        </span>
        <span :if={@busy} class="hl-spin"><.icon name={@status_glyph} class="hl-icon size-5" /></span>
        <.icon
          :if={@status_glyph != :ring and not @busy}
          name={@status_glyph}
          class="hl-icon size-5"
        />
      </span>
      <span :if={@ident} class="hl-item-id">{@ident}</span>
      <div class="hl-item-text">
        <div class="hl-item-title">{render_slot(@title)}</div>
        <div :if={@sub != []} class="hl-item-sub">{render_slot(@sub)}</div>
      </div>
      <span
        :for={mono <- @mono}
        class="hl-mono flex-none truncate text-[color:var(--ink-subtle)]"
        style={"width: #{mono[:width] || "300px"}"}
      >
        {render_slot(mono)}
      </span>
      <div :for={meta <- @meta} class="hl-item-meta" style={meta[:width] && "width: #{meta[:width]}"}>
        {render_slot(meta)}
      </div>
      {render_slot(@actions)}
    </div>
    """
  end

  defp status_glyph(nil, _icon), do: nil
  defp status_glyph(_tone, icon) when is_binary(icon), do: icon
  defp status_glyph("success", nil), do: "hero-check-circle-mini"
  defp status_glyph("error", nil), do: "hero-x-circle-mini"
  defp status_glyph("warning", nil), do: "hero-exclamation-circle-mini"
  defp status_glyph("faint", nil), do: :ring

  defp status_glyph(tone, nil) do
    raise ArgumentError, "list_item with tone #{inspect(tone)} needs a status_icon"
  end

  @doc """
  The ⋯ button at the end of a row or list head, and the menu of actions it opens.

  Each `item` is a verb and its object; one that opens a dialog ends in "…". Items marked
  `danger` are drawn last, after a rule. The menu opens and closes with `Phoenix.LiveView.JS`:
  it closes on a choice, on Escape and on a click outside it, and the button carries
  `aria-expanded` while it is open.

  An item's `on_click` is an event name (pushed with the item's `phx-value-*` attributes) or a
  `%JS{}` such as `JS.navigate(path)`; closing the menu is added to it.

  ## Examples

      <.overflow_menu id="backup-41-menu" label="Actions for the 04:15 backup of /config">
        <:item icon="hero-arrow-path" on_click="restore" phx-value-id="41">Restore…</:item>
        <:item icon="hero-signal" on_click={JS.navigate(~p"/backups/41/log")}>Logs from this run</:item>
        <:item icon="hero-trash" danger on_click="delete" phx-value-id="41">Delete backup</:item>
      </.overflow_menu>
  """
  attr :id, :string,
    required: true,
    doc: "used for the button (`<id>-button`) and the menu (`<id>-menu`)"

  attr :label, :string, required: true, doc: "names what the button acts on"
  attr :menu_label, :string, default: nil, doc: "accessible name of the open menu"

  slot :item,
    required: true,
    validate_attrs: false,
    doc:
      "one action; takes `on_click` (required, event name or `%JS{}`), `icon`, `danger` " <>
        "(boolean) and any other button attribute such as `id` or `phx-value-*`"

  def overflow_menu(assigns) do
    {danger, regular} = Enum.split_with(assigns.item, & &1[:danger])
    assigns = assign(assigns, regular: regular, danger: danger)

    ~H"""
    <div
      id={@id}
      class="hl-more"
      phx-click-away={close_menu(@id)}
      phx-window-keydown={close_menu(@id)}
      phx-key="escape"
    >
      <button
        id={"#{@id}-button"}
        type="button"
        class="hl-btn hl-btn-icon"
        aria-label={@label}
        aria-haspopup="menu"
        aria-expanded="false"
        aria-controls={"#{@id}-menu"}
        phx-click={toggle_menu(@id)}
      >
        <.icon name="hero-ellipsis-horizontal" class="hl-icon size-5" />
      </button>
      <div id={"#{@id}-menu"} class="hl-menu hidden" role="menu" aria-label={@menu_label}>
        <.menu_button :for={item <- @regular} item={item} menu_id={@id} />
        <hr :if={@danger != []} />
        <.menu_button :for={item <- @danger} item={item} menu_id={@id} />
      </div>
    </div>
    """
  end

  attr :item, :map, required: true
  attr :menu_id, :string, required: true

  defp menu_button(assigns) do
    assigns =
      assign(assigns,
        click: item_click(assigns.item, assigns.menu_id),
        attrs: assigns_to_attributes(assigns.item, [:on_click, :icon, :danger])
      )

    ~H"""
    <button
      type="button"
      role="menuitem"
      data-danger={@item[:danger] == true}
      phx-click={@click}
      {@attrs}
    >
      <.icon :if={@item[:icon]} name={@item[:icon]} class="hl-icon size-4" />
      {render_slot(@item)}
    </button>
    """
  end

  defp item_click(%{on_click: event}, menu_id) when is_binary(event),
    do: event |> JS.push() |> close_menu(menu_id)

  defp item_click(%{on_click: %JS{} = js}, menu_id), do: close_menu(js, menu_id)

  defp item_click(_item, menu_id) do
    raise ArgumentError, "overflow_menu #{menu_id}: every item needs an on_click"
  end

  defp toggle_menu(id) do
    JS.toggle(to: "##{id}-menu")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "##{id}-button")
  end

  defp close_menu(js \\ %JS{}, id) do
    js
    |> JS.hide(to: "##{id}-menu")
    |> JS.set_attribute({"aria-expanded", "false"}, to: "##{id}-button")
  end

  # ---------------------------------------------------------------------------
  # Status
  # ---------------------------------------------------------------------------

  @doc """
  The current state of a running thing: a dot and a word in one tone.

  | Tone | Words |
  | --- | --- |
  | success | Running, Active, Protected, Synced, Valid, Completed |
  | info | Deploying, In progress |
  | warning | Pending, Suspended, Action needed, Expiring |
  | error | Failed, Removing, Unprotected, Never succeeded, Expired |
  | neutral | Stopped, Archived, Not backed up, Network share |

  ## Examples

      <.pill tone="success">Running</.pill>
      <.pill tone="neutral">Stopped</.pill>
  """
  attr :id, :string, default: nil
  attr :tone, :string, required: true, values: ~w(success info warning error neutral)
  attr :rest, :global
  slot :inner_block, required: true, doc: "the state word, in sentence case"

  def pill(assigns) do
    ~H"""
    <span id={@id} class={["hl-pill", pill_tone(@tone)]} {@rest}>
      <span class="hl-dot"></span>{render_slot(@inner_block)}
    </span>
    """
  end

  defp pill_tone("neutral"), do: nil
  defp pill_tone(tone) when tone in ~w(success info warning error), do: "hl-#{tone}"

  @doc """
  A state inside a line of text or a key–value row: a dot and the words, in the tone's colour.

  ## Examples

      <.state tone="success">Running · healthy</.state>
      <.state tone="subtle">Not backed up</.state>
  """
  attr :id, :string, default: nil
  attr :tone, :string, required: true, values: @state_tones
  attr :rest, :global
  slot :inner_block, required: true

  def state(assigns) do
    ~H"""
    <span id={@id} class={["hl-state", state_tone(@tone)]} {@rest}>{render_slot(@inner_block)}</span>
    """
  end

  defp state_tone(tone) when tone in @state_tones, do: "hl-ink-#{tone}"

  @doc """
  A message that stays on the page beside what it is about: what happened, how to fix it, then
  the raw detail behind "Details".

  Error notices are announced (`role="alert"`). `success` has no default icon, so it needs
  `icon`.

  ## Examples

      <.notice id="destination-error" tone="error" title="The backup destination is not writable">
        Mount the folder into the homelab-iab container at the same path, then check again.
        <:details>{inspect(@reason)}</:details>
      </.notice>
  """
  attr :id, :string, default: nil
  attr :tone, :string, required: true, values: ~w(success info warning error)
  attr :title, :string, required: true, doc: "what happened"
  attr :icon, :string, default: nil, doc: "overrides the tone's icon"
  attr :rest, :global
  slot :inner_block, required: true, doc: "how to fix it, or what follows"
  slot :details, doc: "raw detail, shown in mono behind a Details disclosure"

  def notice(assigns) do
    assigns = assign(assigns, :glyph, assigns.icon || notice_icon(assigns.tone))

    ~H"""
    <div
      id={@id}
      class={["hl-notice", "hl-#{@tone}"]}
      role={@tone == "error" && "alert"}
      {@rest}
    >
      <.icon name={@glyph} class="hl-icon size-4" />
      <div>
        <strong>{@title}</strong>
        <p>{render_slot(@inner_block)}</p>
        <details :if={@details != []}>
          <summary class="hl-subtle">Details</summary>
          <code class="hl-mono">{render_slot(@details)}</code>
        </details>
      </div>
    </div>
    """
  end

  defp notice_icon("error"), do: "hero-exclamation-triangle"
  defp notice_icon("warning"), do: "hero-exclamation-circle"
  defp notice_icon("info"), do: "hero-information-circle"

  defp notice_icon(tone),
    do: raise(ArgumentError, "notice with tone #{inspect(tone)} needs an icon")

  @doc """
  What a list or section shows when it has nothing: an icon on a dotted field, what is missing,
  and what happens next.

  The title names what is missing; the line under it gives the next fact, with the action as a
  link when the user can take it. A load failure is a `notice`, not an empty state.

  ## Examples

      <.empty_state id="backups-empty" icon="hero-archive-box" title="No backups of /config yet">
        The first one runs tonight at 04:00.
        <.link phx-click="backup_now">Back up now</.link>
      </.empty_state>
  """
  attr :id, :string, default: nil
  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :rest, :global
  slot :inner_block, required: true, doc: "one line on what happens next"

  def empty_state(assigns) do
    ~H"""
    <div id={@id} class="hl-empty" {@rest}>
      <div class="hl-empty-mark"><.icon name={@icon} class="hl-icon size-6" /></div>
      <strong>{@title}</strong>
      <p>{render_slot(@inner_block)}</p>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Settings
  # ---------------------------------------------------------------------------

  @doc """
  One section of a settings page: a band with its title, then `setting_row`s.

  Leave out a `description` that only restates the title. The Danger section (`danger`) is last
  on its page. A table that belongs to a row follows that row as a `table_well`.

  ## Examples

      <.settings_group id="settings-instance" title="Instance">
        <.setting_row label="Instance name" help="Shown in the sidebar and the browser tab.">
          <input class="hl-input" name="instance_name" value={@name} aria-label="Instance name" />
        </.setting_row>
      </.settings_group>
  """
  attr :id, :string, default: nil
  attr :title, :string, required: true
  attr :description, :string, default: nil, doc: "one line on what the section controls"
  attr :danger, :boolean, default: false, doc: "the Danger section"
  attr :rest, :global
  slot :inner_block, required: true

  def settings_group(assigns) do
    ~H"""
    <section id={@id} class={["hl-group", @danger && "hl-group-danger"]} {@rest}>
      <div class="hl-group-head">
        <h2>{@title}</h2>
        <p :if={@description}>{@description}</p>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  @doc """
  One row of a `settings_group`: the label and what the value does on the left, the control on
  the right, and an optional note under the control.

  The help line says what the value does or what changing it causes; leave it out when it would
  only restate the label. The note gives a fact about the current value, such as what it was
  before an unsaved change.

  ## Examples

      <.setting_row id="setting-https" label="Enforce HTTPS" help="Serves plain HTTP when off.">
        <.switch id="https-switch" checked={@https} label="Enforce HTTPS" phx-click="toggle_https" />
        <:note>Certificate valid until Feb 11, 2027</:note>
      </.setting_row>
  """
  attr :id, :string, default: nil
  attr :label, :string, required: true
  attr :mono, :boolean, default: false, doc: "the label is an identifier, such as a volume's name"
  attr :help, :string, default: nil
  attr :rest, :global
  slot :inner_block, required: true, doc: "the control"
  slot :note, doc: "a fact about the current value, under the control"

  def setting_row(assigns) do
    ~H"""
    <div id={@id} class="hl-setting" {@rest}>
      <div>
        <div class="hl-setting-label">
          <span :if={@mono} class="hl-mono">{@label}</span>{if(!@mono, do: @label)}
        </div>
        <div :if={@help} class="hl-setting-help">{@help}</div>
      </div>
      <div class="hl-setting-control">
        {render_slot(@inner_block)}
        <span :for={note <- @note} class="hl-setting-note">{render_slot(note)}</span>
      </div>
    </div>
    """
  end

  @doc """
  On or off for one setting: a button with `role="switch"`.

  The row's label names what is switched, so the switch has no text; `label` is its accessible
  name. When it can't be changed it is `disabled` and the row's help says why. Wire it with
  `phx-click`.

  ## Examples

      <.switch id="prereleases-switch" checked={@show_prereleases} label="Show prereleases"
        phx-click="toggle_prereleases" />
  """
  attr :id, :string, default: nil
  attr :checked, :boolean, required: true
  attr :label, :string, required: true, doc: "accessible name; the row's label"
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(name value form)

  def switch(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      class="hl-switch"
      role="switch"
      aria-checked={to_string(@checked)}
      aria-label={@label}
      disabled={@disabled}
      {@rest}
    >
    </button>
    """
  end

  @doc """
  The `switch` as a field of a form, for a setting saved with the others on its page.

  It is a checkbox, so its value rides the form's change and submit events, and it moves on
  click. A hidden input of the same name posts the value of `off` while it is off, so a save can
  tell off from not on the page.

  ## Examples

      <.form_switch id="dns-sandbox" name="dns[use_sandbox]" checked={@sandbox == "true"}
        label="Use sandbox API" />
  """
  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :checked, :boolean, required: true
  attr :label, :string, required: true, doc: "accessible name; the row's label"
  attr :disabled, :boolean, default: false
  attr :on, :string, default: "true", doc: "what it posts while it is on"
  attr :off, :string, default: "false", doc: "what it posts while it is off"

  def form_switch(assigns) do
    ~H"""
    <label class={["inline-flex", if(@disabled, do: "cursor-default", else: "cursor-pointer")]}>
      <input type="hidden" name={@name} value={@off} disabled={@disabled} />
      <input
        type="checkbox"
        id={@id}
        name={@name}
        value={@on}
        role="switch"
        checked={@checked}
        disabled={@disabled}
        aria-label={@label}
        class="peer sr-only"
      />
      <span
        class={[
          "hl-switch",
          "peer-checked:border-primary peer-checked:bg-primary",
          "peer-checked:after:bg-primary-content peer-checked:after:[transform:translateX(16px)]",
          "peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2",
          "peer-focus-visible:outline-primary-text",
          "peer-disabled:cursor-default peer-disabled:opacity-50"
        ]}
        aria-hidden="true"
      >
      </span>
    </label>
    """
  end

  @doc """
  The bar at the foot of a settings page while something is unsaved: how many changes and which,
  any consequence as a pill, then Discard and the confirm button.

  It renders nothing while `changes` is empty. Render it in the `footer` slot of `Layouts.app`,
  which places it under the page column.

  ## Examples

      <.savebar id="settings-savebar" changes={Enum.map(@diff, & &1.label)}>
        <:consequence><.pill tone="warning">Recreates the container</.pill></:consequence>
        <:actions>
          <button type="button" class="hl-btn" phx-click="discard">Discard</button>
          <button type="button" class="hl-btn hl-btn-primary" phx-click="review">Review &amp; recreate</button>
        </:actions>
      </.savebar>
  """
  attr :id, :string, default: nil
  attr :changes, :list, required: true, doc: "the name of each unsaved change"
  attr :rest, :global
  slot :consequence, doc: "what saving causes, as a pill"
  slot :actions, required: true, doc: "Discard, then the confirm button"

  def savebar(assigns) do
    assigns = assign(assigns, :count, length(assigns.changes))

    ~H"""
    <div :if={@count > 0} id={@id} class="hl-savebar" {@rest}>
      <div class="hl-row">
        <p>
          <b>{@count} unsaved {if @count == 1, do: "change", else: "changes"}</b>
          · {Enum.join(@changes, ", ")}
        </p>
        {render_slot(@consequence)}
      </div>
      <div class="hl-row flex-nowrap">{render_slot(@actions)}</div>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Facts and measurements
  # ---------------------------------------------------------------------------

  @doc """
  Facts about one part of a thing: a titled card of `kv_row`s.

  The head names the part (Container, Network, Data) with its icon and may hold one `aside`,
  such as when it started.

  ## Examples

      <.kv_card id="overview-container" title="Container" icon="hero-cube"
        aside="Started Dec 15, 22:15">
        <.kv_row icon="hero-cube" label="Image"><span class="hl-mono">{@image}</span></.kv_row>
        <.kv_row icon="hero-signal" label="State">
          <.state tone="success">Running · healthy</.state>
        </.kv_row>
      </.kv_card>
  """
  attr :id, :string, default: nil
  attr :title, :string, required: true
  attr :icon, :string, default: nil, doc: "an 18px icon before the title"
  attr :aside, :string, default: nil, doc: "one fact on the right of the head"
  attr :rest, :global
  slot :inner_block, required: true, doc: "the `kv_row`s"

  def kv_card(assigns) do
    ~H"""
    <div id={@id} class="hl-kv" {@rest}>
      <div class="hl-kv-head">
        <.icon :if={@icon} name={@icon} class="hl-icon size-[18px]" />{@title}<span
          :if={@aside}
          class="hl-kv-aside"
        >{@aside}</span>
      </div>
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  One fact in a `kv_card`: a faint icon, the label, and the value right-aligned.

  Machine values go in `<span class="hl-mono">`; a state is a `<.state>`. Show the effective
  value, never "inherit".

  ## Examples

      <.kv_row id="kv-restart" icon="hero-arrow-path" label="Restart policy">Unless stopped</.kv_row>
  """
  attr :id, :string, default: nil
  attr :label, :string, required: true
  attr :icon, :string, default: nil
  attr :rest, :global
  slot :inner_block, required: true, doc: "the value"

  def kv_row(assigns) do
    ~H"""
    <div id={@id} class="hl-kv-row" {@rest}>
      <.icon :if={@icon} name={@icon} class="hl-icon size-4" />
      <span class="hl-kv-key">{@label}</span>
      <span class="hl-kv-value">{render_slot(@inner_block)}</span>
    </div>
    """
  end

  @doc """
  A value in a `kv_card` that is entered somewhere else, with a button that copies it.

  ## Examples

      <.copy_row label="Redirect address" copy_label="Copy redirect address" value={@url} />
  """
  attr :label, :string, required: true
  attr :copy_label, :string, required: true, doc: "the copy button's accessible name"
  attr :value, :string, required: true

  def copy_row(assigns) do
    ~H"""
    <div class="hl-kv-row">
      <span class="hl-kv-key">{@label}</span>
      <span class="hl-kv-value"><span class="hl-mono select-all">{@value}</span></span>
      <.copy_button label={@copy_label} value={@value} />
    </div>
    """
  end

  @doc """
  An icon button that copies `value`, beside where it is shown.

  ## Examples

      <span class="hl-mono select-all">{@address}</span>
      <.copy_button label="Copy the IMAP address" value={@address} />
  """
  attr :label, :string, required: true, doc: "the button's accessible name"
  attr :value, :string, required: true

  def copy_button(assigns) do
    assigns = assign(assigns, :id, "copy-#{:erlang.phash2(assigns.value)}")

    ~H"""
    <button
      type="button"
      id={@id}
      phx-hook=".CopyButton"
      phx-update="ignore"
      data-copy-text={@value}
      class="hl-btn hl-btn-icon"
      aria-label={@label}
      title="Copy to clipboard"
    >
      <.icon name="hero-clipboard-document" class="hl-icon size-4" />
    </button>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyButton">
      // The button is phx-update="ignore", so its contents are this hook's alone: a
      // LiveView patch cannot put the clipboard icon back mid-confirmation. The icon is
      // read once, at mount, so a second click during the confirmation cannot capture
      // the check mark as the thing to restore.
      export default {
        mounted() {
          const original = this.el.innerHTML
          this.el.addEventListener("click", () => {
            const text = this.el.dataset.copyText
            navigator.clipboard.writeText(text).then(() => {
              this.el.innerHTML = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20" fill="currentColor" class="size-4 text-success-text"><path fill-rule="evenodd" d="M16.704 4.153a.75.75 0 0 1 .143 1.052l-8 10.5a.75.75 0 0 1-1.127.075l-4.5-4.5a.75.75 0 0 1 1.06-1.06l3.894 3.893 7.48-9.817a.75.75 0 0 1 1.05-.143Z" clip-rule="evenodd" /></svg>`
              clearTimeout(this.restore)
              this.restore = setTimeout(() => { this.el.innerHTML = original }, 1500)
            })
          })
        },
        destroyed() {
          clearTimeout(this.restore)
        }
      }
    </script>
    """
  end

  @doc """
  One measured series: its title and figures, an optional total, the chart, then what was
  measured. This is the card only; the chart is the caller's (for example `area_chart`).

  ## Examples

      <.metric_card id="traffic-requests" title="Requests" value="78.1K">
        <:figure label="2xx">77.0K</:figure>
        <:figure label="5xx">18</:figure>
        <:chart><.area_chart ... /></:chart>
        <:foot icon="hero-globe-alt">plex.homelab.kregel.dev</:foot>
        <:foot icon="hero-lock-closed">LAN only</:foot>
      </.metric_card>
  """
  attr :id, :string, default: nil
  attr :title, :string, required: true
  attr :value, :string, default: nil, doc: "a total, shown large under the head"
  attr :rest, :global

  slot :figure, doc: "a summary figure in the head" do
    attr :label, :string, required: true
  end

  slot :chart, required: true

  slot :foot, doc: "one fact about what was measured" do
    attr :icon, :string
  end

  def metric_card(assigns) do
    ~H"""
    <div id={@id} class="hl-metric" {@rest}>
      <div class="hl-metric-head">
        <h3>{@title}</h3>
        <div :if={@figure != []} class="hl-figures">
          <span :for={figure <- @figure}>{figure.label}<b>{render_slot(figure)}</b></span>
        </div>
      </div>
      <div :if={@value} class="hl-metric-value">{@value}</div>
      <div class="hl-chart">{render_slot(@chart)}</div>
      <div :if={@foot != []} class="hl-metric-foot">
        <span :for={foot <- @foot}>
          <.icon :if={foot[:icon]} name={foot[:icon]} class="hl-icon size-3.5" />{render_slot(foot)}
        </span>
      </div>
    </div>
    """
  end

  @doc """
  Rows of records to compare, on a sunken well with no card around it.

  The first column is the record's name; numbers align right (`num`); hosts and paths are mono
  (`mono`). An empty cell is an em dash. `rows` may be a stream.

  ## Examples

      <.table_well id="ports" rows={@ports} row_id={&"port-\#{&1.port}"}>
        <:col :let={p} label="Port" mono>{p.port}</:col>
        <:col :let={p} label="Size" num>{p.size}</:col>
        <:action :let={p}>
          <button type="button" class="hl-btn hl-btn-icon" aria-label={"Remove port \#{p.port}"}
            phx-click="remove_port" phx-value-port={p.port}>
            <.icon name="hero-trash" class="hl-icon size-4" />
          </button>
        </:action>
      </.table_well>
  """
  attr :id, :string, required: true, doc: "the tbody's id"
  attr :rows, :list, required: true
  attr :row_id, :any, default: nil, doc: "the function for generating the row id"
  attr :row_click, :any, default: nil, doc: "the function for handling phx-click on each row"

  attr :row_item, :any,
    default: &Function.identity/1,
    doc: "the function for mapping each row before calling the :col and :action slots"

  slot :col, required: true do
    attr :label, :string
    attr :num, :boolean, doc: "right-aligned tabular figures"
    attr :mono, :boolean, doc: "a machine value"
  end

  slot :action, doc: "controls in the last column"

  def table_well(assigns) do
    assigns =
      with %{rows: %Phoenix.LiveView.LiveStream{}} <- assigns do
        assign(assigns, row_id: assigns.row_id || fn {id, _item} -> id end)
      end

    ~H"""
    <div class="hl-table-well">
      <table class="hl-table">
        <thead>
          <tr>
            <th :for={col <- @col} class={col[:num] && "hl-num"}>{col[:label]}</th>
            <th :if={@action != []}><span class="sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody id={@id} phx-update={is_struct(@rows, Phoenix.LiveView.LiveStream) && "stream"}>
          <tr
            :for={row <- @rows}
            id={@row_id && @row_id.(row)}
            class={@row_click && "cursor-pointer"}
          >
            <td
              :for={col <- @col}
              class={[col[:num] && "hl-num", col[:mono] && "hl-mono"]}
              phx-click={@row_click && @row_click.(row)}
            >
              {render_slot(col, @row_item.(row))}
            </td>
            <td :if={@action != []} class="w-0">
              <div class="hl-row flex-nowrap justify-end">
                <%= for action <- @action do %>
                  {render_slot(action, @row_item.(row))}
                <% end %>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  @doc """
  A container's output on a sunken surface: a head saying what is shown with Follow and Refresh,
  then one line each with its time, its stream, then its text.

  `lines` are maps with `:text` and `:stream` (`:stdout`, `:stderr` or `:tty`), such as
  `Homelab.Docker.LogLine`, and an optional `:time`. A stderr line carries
  `data-stream="stderr"` and the label `err`; its text keeps the normal colour. The body is
  400px tall, scrolls, and is kept scrolled to the newest line.

  The Follow switch shows when `follow` is a boolean and pushes `on_follow`; Refresh shows when
  `on_refresh` is given and is disabled while `refreshing`.

  ## Examples

      <.log_view id="deployment-logs" summary="Last 200 lines · stdout and stderr"
        lines={@log_lines} follow={@follow_logs} on_follow="toggle_follow_logs"
        on_refresh="refresh_logs" refreshing={@logs_loading} />
  """
  attr :id, :string, required: true
  attr :summary, :string, required: true, doc: "what is shown, such as \"Last 200 lines\""
  attr :lines, :list, required: true
  attr :follow, :boolean, default: nil, doc: "whether Follow is on; no switch when nil"
  attr :on_follow, :any, default: nil, doc: "event or %JS{} the Follow switch pushes"
  attr :on_refresh, :any, default: nil, doc: "event or %JS{} for Refresh; no button when nil"
  attr :refreshing, :boolean, default: false

  def log_view(assigns) do
    if is_boolean(assigns.follow) and is_nil(assigns.on_follow) do
      raise ArgumentError, "log_view #{assigns.id}: a Follow switch needs on_follow"
    end

    ~H"""
    <div id={@id} class="hl-log">
      <div class="hl-log-head">
        <span>{@summary}</span>
        <div :if={is_boolean(@follow) or @on_refresh} class="hl-log-tools">
          <span :if={is_boolean(@follow)} class="hl-log-follow">
            Follow<.switch
              id={"#{@id}-follow"}
              checked={@follow}
              label="Follow"
              phx-click={@on_follow}
            />
          </span>
          <button
            :if={@on_refresh}
            id={"#{@id}-refresh"}
            type="button"
            class="hl-btn hl-btn-sm hl-btn-secondary"
            phx-click={@on_refresh}
            disabled={@refreshing}
          >
            Refresh
          </button>
        </div>
      </div>
      <div id={"#{@id}-body"} class="hl-log-body h-[400px] overflow-y-auto" phx-hook=".ScrollToEnd">
        <div
          :for={line <- @lines}
          class="hl-log-line"
          data-stream={line.stream == :stderr && "stderr"}
        >
          <span :if={Map.get(line, :time)} class="hl-log-time">{Map.get(line, :time)}</span>
          <span class="hl-log-stream">{if line.stream == :stderr, do: "err"}</span>
          <span class="hl-log-text">{line.text}</span>
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ScrollToEnd">
        export default {
          mounted() { this.el.scrollTop = this.el.scrollHeight },
          updated() { this.el.scrollTop = this.el.scrollHeight }
        }
      </script>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Overlays and controls
  # ---------------------------------------------------------------------------

  @doc """
  A decision or short form that must finish before anything else, over a dimmed page.

  The title asks or names the task; the confirm button repeats its verb ("Recreate now"), with
  the way out to its left. A deletion offers "Keep it" and confirms with `hl-btn-confirm`.
  Escape and a click outside the dialog run `on_cancel`. Render it with `:if` while it is open.

  ## Examples

      <.dialog :if={@confirm_recreate} id="recreate-dialog" icon="hero-arrow-path"
        title="Recreate nextcloud?" sub="Data in volumes is left in place." on_cancel="close_recreate">
        <p class="hl-muted">The app restarts briefly.</p>
        <:actions>
          <button type="button" class="hl-btn" phx-click="close_recreate">Cancel</button>
          <button type="button" class="hl-btn hl-btn-primary" phx-click="recreate">Recreate now</button>
        </:actions>
      </.dialog>
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :sub, :string, default: nil, doc: "one line under the title"
  attr :icon, :string, required: true, doc: "shown in the head's tile"

  attr :size, :string,
    default: "md",
    values: ~w(md lg xl),
    doc: "`lg` is 32rem wide, for a form, and `xl` 42rem, for a list with controls on each row"

  attr :on_cancel, :any, required: true, doc: "event or %JS{} for Escape and a click outside"
  slot :inner_block, required: true, doc: "the body, which scrolls when the window is short"
  slot :actions, required: true, doc: "the way out, then the confirm button"

  def dialog(assigns) do
    ~H"""
    <div
      id={@id}
      class="hl-overlay fixed inset-0 z-50 rounded-none"
      phx-window-keydown={@on_cancel}
      phx-key="escape"
    >
      <div
        id={"#{@id}-panel"}
        class={[
          "hl-dialog flex max-h-[90vh] flex-col",
          @size == "lg" && "max-w-lg",
          @size == "xl" && "max-w-2xl"
        ]}
        role="dialog"
        aria-modal="true"
        aria-labelledby={"#{@id}-title"}
        phx-click-away={@on_cancel}
      >
        <div class="hl-dialog-head">
          <.tile icon={@icon} size="lg" tone="primary" />
          <div>
            <h3 id={"#{@id}-title"}>{@title}</h3>
            <p :if={@sub} class="hl-subtle">{@sub}</p>
          </div>
        </div>
        <div class="hl-dialog-body min-h-0 overflow-y-auto">{render_slot(@inner_block)}</div>
        <div class="hl-dialog-foot">{render_slot(@actions)}</div>
      </div>
    </div>
    """
  end

  @doc """
  Up to five views or filters of one page, such as a time range; the selected one is filled.

  `hang` starts the bar at the content edge under other text: the first option's text lines up
  with that text and the bar's background hangs into the margin. Not for a bar at the end of a
  row.

  ## Examples

      <.segmented id="range" label="Time range">
        <:option :for={r <- ~w(30m 3h 24h)} selected={r == @range} phx-click="range"
          phx-value-range={r}>{r}</:option>
      </.segmented>
  """
  attr :id, :string, default: nil
  attr :label, :string, required: true, doc: "accessible name of the group"
  attr :hang, :boolean, default: false
  attr :rest, :global

  slot :option,
    required: true,
    validate_attrs: false,
    doc: "one view; takes `selected` (boolean) and any other button attribute such as `phx-click`"

  def segmented(assigns) do
    ~H"""
    <div
      id={@id}
      class={["hl-seg", @hang && "hl-seg-hang"]}
      role="tablist"
      aria-label={@label}
      {@rest}
    >
      <button
        :for={option <- @option}
        type="button"
        class="hl-tab"
        role="tab"
        aria-selected={to_string(option[:selected] == true)}
        {assigns_to_attributes(option, [:selected])}
      >
        {render_slot(option)}
      </button>
    </div>
    """
  end

  @doc """
  A rounded square holding one icon, as in a dialog head or beside a stat.

  `md` is 28px with a 16px icon; `lg` is 40px with a 20px icon. `tone` tints it.

  ## Examples

      <.tile icon="hero-cube" tone="primary" />
      <.tile icon="hero-trash" size="lg" tone="primary" />
  """
  attr :id, :string, default: nil
  attr :icon, :string, required: true
  attr :size, :string, default: "md", values: ~w(md lg)
  attr :tone, :string, default: nil, values: [nil | ~w(primary success info warning error)]

  def tile(assigns) do
    ~H"""
    <span id={@id} class={["hl-tile", @size == "lg" && "hl-tile-lg", @tone && "hl-#{@tone}"]}>
      <.icon name={@icon} class={["hl-icon", if(@size == "lg", do: "size-5", else: "size-4")]} />
    </span>
    """
  end

  @doc """
  The taped parcel, HIAB's mark, in its three reds and tape. It is decorative: the product name
  beside it is the text.

  ## Examples

      <.logo_mark size={32} />
  """
  attr :size, :integer, default: 32

  def logo_mark(assigns) do
    ~H"""
    <svg
      class="hl-mark"
      width={@size}
      height={@size}
      viewBox="0 0 48 48"
      aria-hidden="true"
    >
      <path d="M24.00 3.10 L42.02 13.25 L24.00 23.40 L5.98 13.25Z" style="fill: var(--mark-top)" />
      <path d="M5.90 34.45 L23.70 44.98 L23.48 24.30 L5.68 13.77Z" style="fill: var(--mark-left)" />
      <path d="M42.10 34.45 L24.30 44.98 L24.52 24.30 L42.32 13.77Z" style="fill: var(--mark-right)" />
      <path d="M30.33 6.16 L36.29 9.60 L17.67 20.35 L11.71 16.91Z" style="fill: var(--mark-tape)" />
      <path
        d="M11.71 16.91 L17.67 20.35 L17.67 30.02 L11.71 26.58Z"
        style="fill: var(--mark-tape-side)"
      />
    </svg>
    """
  end

  # ---------------------------------------------------------------------------
  # Flows
  # ---------------------------------------------------------------------------

  @doc """
  The numbered steps of a flow the person moves through in order, such as first-run setup or
  the New deployment wizard: what is done, where they are, and what is left.

  Steps before `current` are done and carry a check; the current step is filled and carries
  `aria-current="step"`; the rest wait. Between every two steps is a rule, primary when the step
  before it is done. `compact` names only the current step, for a narrow column such as setup's;
  below 640px every stepper is compact. Steps are not links: the way back is the page's Back
  button. There is no failed state; an error belongs in the step's content, as a `notice`.

  ## Examples

      <.stepper id="setup-steps" label="Setup steps" current={2} compact
        steps={["Instance", "Authentication", "Infrastructure", "First space", "Done"]} />
  """
  attr :id, :string, default: nil
  attr :label, :string, required: true, doc: "accessible name of the list, naming the flow"
  attr :steps, :list, required: true, doc: "each step's label, in order"
  attr :current, :integer, required: true, doc: "the current step, counted from 1"
  attr :compact, :boolean, default: false, doc: "names only the current step"

  def stepper(assigns) do
    count = length(assigns.steps)

    unless assigns.current in 1..count//1 do
      raise ArgumentError,
            "stepper #{inspect(assigns.id)}: current #{inspect(assigns.current)} is not one of " <>
              "its #{count} steps"
    end

    ~H"""
    <ol
      id={@id}
      class={["hl-stepper", @compact && "hl-stepper-compact"]}
      aria-label={@label}
    >
      <%= for {label, n} <- Enum.with_index(@steps, 1) do %>
        <li
          :if={n > 1}
          class={["hl-stepper-rule", n - 1 < @current && "hl-stepper-done"]}
          aria-hidden="true"
        >
        </li>
        <li
          class={["hl-stepper-step", n < @current && "hl-stepper-done"]}
          aria-current={n == @current && "step"}
        >
          <span class="hl-stepper-mark">
            <.icon :if={n < @current} name="hero-check" class="hl-icon size-4" />
            {if n >= @current, do: n}
          </span>
          <span class="hl-stepper-label">{label}</span>
        </li>
      <% end %>
    </ol>
    """
  end

  @doc """
  A screen with no sidebar, for screens that run before there is an app to navigate: break-glass
  sign-in and first-run setup. The mark and the product name sit above one centred column.

  `card` is a narrow card for one short form: the title and the body share the card's padded
  stack, and the form's button goes in the body. `flow` is a wide column for one step of a flow:
  the compact `stepper`, the title, the step's cards as the body, then the actions with Back on
  the left and the forward button on the right; a lone button sits on the right. A card has no
  stepper and no actions.

  ## Examples

      <.auth_page id="setup" variant="flow" context="Initial setup">
        <:stepper>
          <.stepper id="setup-steps" label="Setup steps" steps={@steps} current={1} compact />
        </:stepper>
        <:title>Configure your Homelab instance</:title>
        <section class="hl-card"><div class="hl-auth-body">...</div></section>
        <:actions>
          <button type="submit" class="hl-btn hl-btn-primary hl-btn-lifted">Next</button>
        </:actions>
      </.auth_page>

      <.auth_page id="break-glass" variant="card">
        <:title subtitle="Emergency access for when OIDC is unavailable.">
          Break-glass sign in
        </:title>
        <label class="hl-field">Break-glass token<input class="hl-input hl-mono" ... /></label>
        <button type="submit" class="hl-btn hl-btn-primary hl-btn-lifted">Sign in</button>
      </.auth_page>
  """
  attr :id, :string, required: true, doc: "the page; the title is `<id>-title`"
  attr :variant, :string, required: true, values: ~w(card flow)

  attr :context, :string,
    default: nil,
    doc: "subtle text after the product name, such as \"Initial setup\""

  attr :rest, :global

  slot :stepper, doc: "flow only: the flow's compact `stepper`"

  slot :title, required: true, doc: "the page's h1" do
    attr :subtitle, :string, doc: "one line under the title"
  end

  slot :inner_block,
    required: true,
    doc: "the body: in a card, the fields and the button; in a flow, the step's cards"

  slot :actions, doc: "flow only: Back, then the forward button"

  def auth_page(assigns) do
    if assigns.variant == "card" and (assigns.stepper != [] or assigns.actions != []) do
      raise ArgumentError,
            "auth_page #{assigns.id}: a card has no stepper or actions; its button goes in the body"
    end

    assigns = assign(assigns, :subtitle, Enum.find_value(assigns.title, & &1[:subtitle]))

    ~H"""
    <div id={@id} class="hl-auth min-h-screen" {@rest}>
      <div class="hl-auth-brand">
        <.logo_mark size={32} /><span>Homelab-in-a-box</span><span
          :if={@context}
          class="hl-subtle"
        >{@context}</span>
      </div>
      <section
        :if={@variant == "card"}
        class="hl-card hl-auth-card"
        aria-labelledby={"#{@id}-title"}
      >
        <div class="hl-auth-body">
          <.auth_title id={"#{@id}-title"} title={@title} subtitle={@subtitle} />
          {render_slot(@inner_block)}
        </div>
      </section>
      <div :if={@variant == "flow"} class="hl-auth-flow">
        {render_slot(@stepper)}
        <.auth_title id={"#{@id}-title"} title={@title} subtitle={@subtitle} />
        {render_slot(@inner_block)}
        <div :if={@actions != []} class="hl-auth-actions">{render_slot(@actions)}</div>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :title, :list, required: true
  attr :subtitle, :string, default: nil

  defp auth_title(assigns) do
    ~H"""
    <header class="hl-auth-title">
      <h1 id={@id}>{render_slot(@title)}</h1>
      <p :if={@subtitle}>{@subtitle}</p>
    </header>
    """
  end
end
