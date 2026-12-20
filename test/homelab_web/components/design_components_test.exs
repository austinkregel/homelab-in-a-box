defmodule HomelabWeb.DesignComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import HomelabWeb.DesignComponents

  alias Phoenix.LiveView.JS

  defp parse(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp find(doc, selector), do: LazyHTML.query(doc, selector)
  defp count(doc, selector), do: doc |> find(selector) |> Enum.count()
  defp attrs(doc, selector, name), do: doc |> find(selector) |> LazyHTML.attribute(name)
  defp text(doc, selector), do: doc |> find(selector) |> LazyHTML.text() |> squish()
  defp squish(text), do: text |> String.split() |> Enum.join(" ")
  defp classes(doc, selector), do: doc |> attrs(selector, "class") |> Enum.map(&String.split/1)

  # The JS commands a phx-click / phx-click-away attribute carries, as [kind, args] pairs.
  defp js_ops(doc, selector, attribute) do
    [encoded] = attrs(doc, selector, attribute)
    Jason.decode!(encoded)
  end

  describe "slots that pass attributes through" do
    # A slot that declares no attrs is still checked at compile time unless it opts out,
    # so a caller passing `on_click`, `id` or `phx-value-*` fails `--warnings-as-errors`.
    for {component, slot} <- [
          context_bar: :crumb,
          context_bar: :tab,
          overflow_menu: :item,
          segmented: :option
        ] do
      test "#{component} :#{slot} accepts any attribute" do
        %{slots: slots} = HomelabWeb.DesignComponents.__components__()[unquote(component)]
        declared = Enum.find(slots, &(&1.name == unquote(slot)))

        assert declared.attrs == []
        assert declared.validate_attrs == false
      end
    end
  end

  describe "page_header" do
    test "renders the title, each fact and the actions" do
      assigns = %{}

      doc =
        parse(~H"""
        <.page_header id="apps-header" title="Apps">
          <:fact>30 apps in 7 spaces</:fact>
          <:fact class="hl-mono">lscr.io/linuxserver/plex:1.42.2</:fact>
          <:actions><button id="deploy-app" class="hl-btn">Deploy app</button></:actions>
        </.page_header>
        """)

      assert text(doc, "header#apps-header.hl-header > div > h1") == "Apps"
      assert count(doc, "#apps-header .hl-header-facts > span") == 2
      assert text(doc, ".hl-header-facts > span.hl-mono") == "lscr.io/linuxserver/plex:1.42.2"
      assert count(doc, "#apps-header .hl-header-actions > #deploy-app") == 1
    end

    test "leaves out the facts row and the actions when there are none" do
      assigns = %{}
      doc = parse(~H|<.page_header id="h" title="Backups" />|)

      assert count(doc, "#h h1") == 1
      assert count(doc, "#h .hl-header-facts") == 0
      assert count(doc, "#h .hl-header-actions") == 0
    end
  end

  describe "context_bar" do
    test "renders crumbs as links, the object with its status, and marks the current tab" do
      assigns = %{}

      doc =
        parse(~H"""
        <.context_bar id="ctx" title="linuxserver/plex">
          <:crumb navigate="/apps">Apps</:crumb>
          <:crumb navigate="/spaces/3">Media</:crumb>
          <:status><span id="ctx-status" class="hl-pill">Running</span></:status>
          <:tab id="tab-overview" patch="/deployments/1">Overview</:tab>
          <:tab id="tab-logs" patch="/deployments/1?tab=logs" current>Logs</:tab>
        </.context_bar>
        """)

      assert attrs(doc, "#ctx.hl-context .hl-crumbs > a", "href") == ["/apps", "/spaces/3"]
      assert count(doc, "#ctx .hl-crumbs > .hl-crumb-sep") == 2
      assert text(doc, "#ctx .hl-crumbs > strong") == "linuxserver/plex"
      assert count(doc, "#ctx .hl-crumbs > #ctx-status") == 1
      assert attrs(doc, "#ctx nav.hl-pagetabs", "aria-label") == ["linuxserver/plex"]
      assert count(doc, "#ctx nav > a.hl-pagetab") == 2
      assert attrs(doc, "#tab-logs", "aria-current") == ["page"]
      assert attrs(doc, "#tab-logs", "href") == ["/deployments/1?tab=logs"]
      assert count(doc, "#tab-overview[aria-current]") == 0
    end

    test "has no tab bar without tabs" do
      assigns = %{}
      doc = parse(~H|<.context_bar id="ctx" title="Media" />|)

      assert count(doc, "#ctx nav") == 0
      assert text(doc, "#ctx strong") == "Media"
    end
  end

  test "section_heading renders the title and its action" do
    assigns = %{}

    doc =
      parse(~H"""
      <.section_heading id="history" title="History">
        <:actions><a id="all-history" class="hl-subtle" href="/activity">All 130</a></:actions>
      </.section_heading>
      """)

    assert text(doc, "#history.hl-heading > h2") == "History"
    assert count(doc, "#history > #all-history") == 1
  end

  test "item_list wraps its rows in one card and passes stream attributes through" do
    assigns = %{}

    doc =
      parse(~H"""
      <.item_list id="rows" phx-update="stream">
        <div id="row-1">one</div>
      </.item_list>
      """)

    assert attrs(doc, "#rows.hl-list", "phx-update") == ["stream"]
    assert count(doc, "#rows > #row-1") == 1
  end

  describe "list_head" do
    test "renders the icon, title, sub-line and actions" do
      assigns = %{}

      doc =
        parse(~H"""
        <.list_head id="space-head" icon="hero-folder" title="Media" sub="9 apps">
          <:actions><button id="space-actions">⋯</button></:actions>
        </.list_head>
        """)

      assert count(doc, "#space-head.hl-list-head .hl-row > span.hero-folder.hl-icon") == 1
      assert text(doc, "#space-head .hl-row > b") == "Media"
      assert text(doc, "#space-head .hl-row > .hl-subtle") == "9 apps"
      assert count(doc, "#space-head > #space-actions") == 1
    end

    test "makes the title a link when given navigate" do
      assigns = %{}
      doc = parse(~H|<.list_head id="h" title="Media" navigate="/spaces/3" />|)

      assert attrs(doc, "#h .hl-row > a", "href") == ["/spaces/3"]
      assert count(doc, "#h .hl-row > b") == 0
    end
  end

  describe "list_item" do
    test "renders status, identifier, title, sub-line, mono value, meta and actions in order" do
      assigns = %{}

      doc =
        parse(~H"""
        <.list_item id="release-130" tone="success" status="Succeeded" ident="#130">
          <:title>Image update</:title>
          <:sub>1 min 12 s</:sub>
          <:mono>lscr.io/linuxserver/plex:1.42.2</:mono>
          <:meta width="220px">Dec 12, 04:31 by <b>Admin</b></:meta>
          <:actions><button id="release-130-more">⋯</button></:actions>
        </.list_item>
        """)

      status = "#release-130.hl-item > .hl-item-status.hl-ink-success"
      assert attrs(doc, status, "role") == ["img"]
      assert attrs(doc, status, "aria-label") == ["Succeeded"]
      assert count(doc, status <> " > span.hero-check-circle-mini") == 1
      assert text(doc, "#release-130 > .hl-item-id") == "#130"
      assert text(doc, "#release-130 .hl-item-text > .hl-item-title") == "Image update"
      assert text(doc, "#release-130 .hl-item-text > .hl-item-sub") == "1 min 12 s"
      assert attrs(doc, "#release-130 > span.hl-mono", "style") == ["width: 300px"]
      assert attrs(doc, "#release-130 > .hl-item-meta", "style") == ["width: 220px"]
      assert text(doc, "#release-130 > .hl-item-meta > b") == "Admin"
      assert count(doc, "#release-130 > #release-130-more") == 1
    end

    test "uses each tone's own icon, a ring for faint, and a given icon for info" do
      assigns = %{}

      doc =
        parse(~H"""
        <.list_item id="failed" tone="error" status="Failed">
          <:title>a</:title>
        </.list_item>
        <.list_item id="held" tone="warning" status="Action needed">
          <:title>b</:title>
        </.list_item>
        <.list_item id="stopped" tone="faint" status="Stopped">
          <:title>c</:title>
        </.list_item>
        <.list_item id="later" tone="info" status="Scheduled" status_icon="hero-clock-mini">
          <:title>d</:title>
        </.list_item>
        <.list_item id="plain">
          <:title>e</:title>
        </.list_item>
        """)

      assert count(doc, "#failed .hl-item-status.hl-ink-error > .hero-x-circle-mini") == 1
      assert count(doc, "#held .hl-item-status > .hero-exclamation-circle-mini") == 1
      assert count(doc, "#stopped .hl-item-status.hl-ink-faint > span.rounded-full") == 1
      assert count(doc, "#stopped .hl-item-status .hl-icon") == 0
      assert count(doc, "#later .hl-item-status.hl-ink-info > .hero-clock-mini") == 1
      assert count(doc, "#plain .hl-item-status") == 0
    end

    test "refuses a tone without its status word, and info or subtle without an icon" do
      assigns = %{}

      assert_raise ArgumentError, ~r/needs its status word/, fn ->
        rendered_to_string(~H|<.list_item tone="success">
  <:title>a</:title>
</.list_item>|)
      end

      assert_raise ArgumentError, ~r/needs a status_icon/, fn ->
        rendered_to_string(~H|<.list_item tone="subtle" status="Volume">
  <:title>a</:title>
</.list_item>|)
      end
    end
  end

  describe "overflow_menu" do
    setup do
      assigns = %{}

      doc =
        parse(~H"""
        <.overflow_menu id="m" label="Actions for /config" menu_label="Backup of /config">
          <:item icon="hero-trash" danger on_click="delete" phx-value-id="41">Delete backup</:item>
          <:item icon="hero-arrow-path" on_click="restore" phx-value-id="41">Restore…</:item>
          <:item on_click={JS.navigate("/backups/41")}>Logs from this run</:item>
        </.overflow_menu>
        """)

      %{doc: doc}
    end

    test "names its button and starts closed", %{doc: doc} do
      button = "#m.hl-more > button#m-button.hl-btn.hl-btn-icon"
      assert attrs(doc, button, "aria-label") == ["Actions for /config"]
      assert attrs(doc, button, "aria-haspopup") == ["menu"]
      assert attrs(doc, button, "aria-expanded") == ["false"]
      assert attrs(doc, button, "aria-controls") == ["m-menu"]
      assert count(doc, button <> " > .hero-ellipsis-horizontal") == 1

      assert attrs(doc, "#m > #m-menu.hl-menu.hidden", "role") == ["menu"]
      assert attrs(doc, "#m-menu", "aria-label") == ["Backup of /config"]
    end

    test "draws danger items last, after a rule", %{doc: doc} do
      items = doc |> find("#m-menu > *") |> Enum.map(&LazyHTML.tag/1) |> List.flatten()
      assert items == ["button", "button", "hr", "button"]

      assert text(doc, "#m-menu > button:last-child") == "Delete backup"
      assert count(doc, "#m-menu > button:last-child[data-danger]") == 1
      assert count(doc, "#m-menu > button[data-danger]") == 1
      assert attrs(doc, "#m-menu > button:last-child", "role") == ["menuitem"]
      assert attrs(doc, "#m-menu > button:last-child", "phx-value-id") == ["41"]
    end

    test "opens and closes with JS commands, and closes on a choice", %{doc: doc} do
      assert [["toggle", %{"to" => "#m-menu"}], ["toggle_attr", toggle]] =
               js_ops(doc, "#m-button", "phx-click")

      assert toggle["attr"] == ["aria-expanded", "true", "false"]
      assert toggle["to"] == "#m-button"

      for binding <- ~w(phx-click-away phx-window-keydown) do
        assert [["hide", %{"to" => "#m-menu"}], ["set_attr", _]] = js_ops(doc, "#m", binding)
      end

      assert attrs(doc, "#m", "phx-key") == ["escape"]

      [restore | _] = doc |> find("#m-menu > button:first-child") |> Enum.to_list()
      [encoded] = LazyHTML.attribute(restore, "phx-click")

      assert [["push", %{"event" => "restore"}], ["hide", %{"to" => "#m-menu"}], ["set_attr", _]] =
               Jason.decode!(encoded)

      assert [["navigate", %{"href" => "/backups/41"}], ["hide", _], ["set_attr", _]] =
               js_ops(doc, "#m-menu > button:nth-child(2)", "phx-click")
    end

    test "has no rule without danger items" do
      assigns = %{}

      doc =
        parse(~H"""
        <.overflow_menu id="m" label="Actions">
          <:item on_click="go">Go</:item>
        </.overflow_menu>
        """)

      assert count(doc, "#m-menu hr") == 0
    end

    test "refuses an item without on_click" do
      assigns = %{}

      assert_raise ArgumentError, ~r/every item needs an on_click/, fn ->
        rendered_to_string(~H"""
        <.overflow_menu id="m" label="Actions">
          <:item>Go</:item>
        </.overflow_menu>
        """)
      end
    end
  end

  test "switch is a button with role switch, its state and its name" do
    assigns = %{}

    doc =
      parse(~H"""
      <.switch id="on" checked label="Enforce HTTPS" phx-click="toggle_https" />
      <.switch id="off" checked={false} label="Mirror" disabled />
      """)

    assert attrs(doc, "button#on.hl-switch", "role") == ["switch"]
    assert attrs(doc, "#on", "type") == ["button"]
    assert attrs(doc, "#on", "aria-checked") == ["true"]
    assert attrs(doc, "#on", "aria-label") == ["Enforce HTTPS"]
    assert attrs(doc, "#on", "phx-click") == ["toggle_https"]
    assert count(doc, "#on[disabled]") == 0
    assert attrs(doc, "#off", "aria-checked") == ["false"]
    assert count(doc, "#off[disabled]") == 1
  end

  test "pill shows a dot and the word in its tone; neutral has no tone class" do
    assigns = %{}

    doc =
      parse(~H"""
      <.pill id="running" tone="success">Running</.pill>
      <.pill id="stopped" tone="neutral">Stopped</.pill>
      """)

    assert count(doc, "span#running.hl-pill.hl-success > span.hl-dot") == 1
    assert text(doc, "#running") == "Running"
    assert classes(doc, "#stopped") == [["hl-pill"]]
    assert count(doc, "#stopped > .hl-dot") == 1
  end

  test "state is a dot and words in the tone's ink" do
    assigns = %{}

    doc =
      parse(~H"""
      <.state id="healthy" tone="success">Running · healthy</.state>
      <.state id="off" tone="subtle">Not backed up</.state>
      """)

    assert classes(doc, "#healthy") == [["hl-state", "hl-ink-success"]]
    assert text(doc, "#healthy") == "Running · healthy"
    assert classes(doc, "#off") == [["hl-state", "hl-ink-subtle"]]
  end

  describe "notice" do
    test "an error is announced and shows what happened, what to do and the detail" do
      assigns = %{}

      doc =
        parse(~H"""
        <.notice id="n" tone="error" title="Not writable">
          Mount the folder, then check again.
          <:details>{"{:error, :eacces}"}</:details>
        </.notice>
        """)

      assert attrs(doc, "#n.hl-notice.hl-error", "role") == ["alert"]
      assert count(doc, "#n > span.hero-exclamation-triangle.hl-icon") == 1
      assert text(doc, "#n > div > strong") == "Not writable"
      assert text(doc, "#n > div > p") == "Mount the folder, then check again."
      assert text(doc, "#n details > summary") == "Details"
      assert text(doc, "#n details > code.hl-mono") == "{:error, :eacces}"
    end

    test "a warning is not an alert and has no details without them" do
      assigns = %{}

      doc =
        parse(~H"""
        <.notice id="n" tone="warning" title="This change recreates the container">
          The app restarts briefly.
        </.notice>
        """)

      assert count(doc, "#n.hl-warning[role]") == 0
      assert count(doc, "#n > .hero-exclamation-circle") == 1
      assert text(doc, "#n p") == "The app restarts briefly."
      assert count(doc, "#n details") == 0
    end

    test "an info notice uses the information icon; a success notice needs its own" do
      assigns = %{}

      doc =
        parse(~H"""
        <.notice id="i" tone="info" title="Images are held for 7 days">Then offered.</.notice>
        <.notice id="s" tone="success" title="Saved" icon="hero-check-circle">Applied.</.notice>
        """)

      assert count(doc, "#i.hl-info > .hero-information-circle") == 1
      assert count(doc, "#s.hl-success > .hero-check-circle") == 1

      assert_raise ArgumentError, ~r/needs an icon/, fn ->
        rendered_to_string(~H|<.notice tone="success" title="Saved">Applied.</.notice>|)
      end
    end
  end

  test "empty_state shows the icon on its field, what is missing and what comes next" do
    assigns = %{}

    doc =
      parse(~H"""
      <.empty_state id="e" icon="hero-archive-box" title="No backups of /config yet">
        The first one runs tonight at 04:00.
      </.empty_state>
      """)

    assert count(doc, "#e.hl-empty > .hl-empty-mark > .hero-archive-box") == 1
    assert text(doc, "#e > strong") == "No backups of /config yet"
    assert text(doc, "#e > p") == "The first one runs tonight at 04:00."
  end

  describe "settings_group and setting_row" do
    test "a group has its band, then rows of label, help, control and note" do
      assigns = %{}

      doc =
        parse(~H"""
        <.settings_group id="g" title="Instance" description="Names and addresses.">
          <.setting_row id="r" label="Instance name" help="Shown in the sidebar.">
            <input id="name-input" class="hl-input" />
            <:note>Was “Homelab”</:note>
          </.setting_row>
        </.settings_group>
        """)

      assert text(doc, "section#g.hl-group > .hl-group-head > h2") == "Instance"
      assert text(doc, "#g .hl-group-head > p") == "Names and addresses."
      assert count(doc, "#g.hl-group-danger") == 0
      assert text(doc, "#g > #r.hl-setting .hl-setting-label") == "Instance name"
      assert text(doc, "#r .hl-setting-help") == "Shown in the sidebar."
      assert count(doc, "#r .hl-setting-control > #name-input") == 1
      assert text(doc, "#r .hl-setting-control > .hl-setting-note") == "Was “Homelab”"
    end

    test "the danger group is marked, and a row without help has none" do
      assigns = %{}

      doc =
        parse(~H"""
        <.settings_group id="g" title="Danger" danger>
          <.setting_row id="r" label="Run setup again"><button>Run</button></.setting_row>
        </.settings_group>
        """)

      assert count(doc, "#g.hl-group.hl-group-danger") == 1
      assert count(doc, "#g .hl-group-head > p") == 0
      assert count(doc, "#r .hl-setting-help") == 0
      assert count(doc, "#r .hl-setting-note") == 0
    end
  end

  describe "form_switch" do
    test "posts true while on and false while off, as a switch named after its row" do
      assigns = %{}

      on = parse(~H|<.form_switch id="s" name="g[on]" checked label="Send" />|)
      off = parse(~H|<.form_switch id="s" name="g[on]" checked={false} label="Send" />|)

      for doc <- [on, off] do
        assert attrs(doc, "input[name='g[on]']", "value") == ["false", "true"]
        assert attrs(doc, "input[type=checkbox][role=switch]#s", "aria-label") == ["Send"]
        assert count(doc, "input[disabled]") == 0
      end

      assert count(on, "#s[checked]") == 1
      assert count(off, "#s[checked]") == 0
    end

    test "disabled, posts nothing" do
      assigns = %{}
      doc = parse(~H|<.form_switch name="g[on]" checked label="Send" disabled />|)
      assert count(doc, "input[disabled]") == 2
    end
  end

  describe "dialog" do
    test "keeps its head and buttons in the window and scrolls its body" do
      assigns = %{}

      doc =
        parse(~H"""
        <.dialog id="d" icon="hero-cube" title="Install" size="lg" on_cancel="close">
          <p id="body">Long</p>
          <:actions><button id="go">Go</button></:actions>
        </.dialog>
        """)

      [panel] = classes(doc, "#d-panel")
      assert "max-h-[90vh]" in panel and "max-w-lg" in panel
      assert count(doc, "#d-panel > .hl-dialog-body.overflow-y-auto > #body") == 1
      assert count(doc, "#d-panel > .hl-dialog-foot > #go") == 1
    end

    test "is the usual width unless asked" do
      assigns = %{}

      doc =
        parse(~H"""
        <.dialog id="d" icon="hero-cube" title="Delete?" on_cancel="close">
          Sure?
          <:actions><button>Go</button></:actions>
        </.dialog>
        """)

      refute "max-w-lg" in hd(classes(doc, "#d-panel"))
    end
  end

  describe "savebar" do
    test "says how many changes and which, the consequence, then the actions" do
      assigns = %{}

      doc =
        parse(~H"""
        <.savebar id="s" changes={["Instance name", "Base domain"]}>
          <:consequence><span id="s-pill" class="hl-pill">Recreates</span></:consequence>
          <:actions>
            <button id="discard" class="hl-btn">Discard</button>
            <button id="save" class="hl-btn hl-btn-primary">Save changes</button>
          </:actions>
        </.savebar>
        """)

      assert text(doc, "#s.hl-savebar p > b") == "2 unsaved changes"
      assert text(doc, "#s p") == "2 unsaved changes · Instance name, Base domain"
      assert count(doc, "#s .hl-row > p + #s-pill") == 1
      assert count(doc, "#s .hl-row > #discard + #save") == 1
    end

    test "says change for one, and renders nothing with no changes" do
      assigns = %{}

      one =
        parse(~H"""
        <.savebar id="s" changes={["Instance name"]}>
          <:actions><button>Save</button></:actions>
        </.savebar>
        """)

      none =
        parse(~H"""
        <.savebar id="s" changes={[]}>
          <:actions><button>Save</button></:actions>
        </.savebar>
        """)

      assert text(one, "#s p") == "1 unsaved change · Instance name"
      assert count(none, "#s") == 0
    end
  end

  test "kv_card has its head with icon and aside, and rows of label and value" do
    assigns = %{}

    doc =
      parse(~H"""
      <.kv_card id="c" title="Container" icon="hero-cube" aside="Started Dec 15, 22:15">
        <.kv_row id="image" icon="hero-cube" label="Image">
          <span class="hl-mono">linuxserver/plex:1.42.2</span>
        </.kv_row>
        <.kv_row id="restart" label="Restart policy">Unless stopped</.kv_row>
      </.kv_card>
      """)

    assert count(doc, "#c.hl-kv > .hl-kv-head > .hero-cube.hl-icon") == 1
    assert text(doc, "#c .hl-kv-head > .hl-kv-aside") == "Started Dec 15, 22:15"
    assert count(doc, "#c > .hl-kv-row") == 2
    assert count(doc, "#image > .hero-cube.hl-icon") == 1
    assert text(doc, "#image > .hl-kv-key") == "Image"
    assert text(doc, "#image > .hl-kv-value > .hl-mono") == "linuxserver/plex:1.42.2"
    assert count(doc, "#restart > .hl-icon") == 0
    assert text(doc, "#restart > .hl-kv-value") == "Unless stopped"
  end

  test "metric_card has its head and figures, the total, the chart and what was measured" do
    assigns = %{}

    doc =
      parse(~H"""
      <.metric_card id="m" title="Requests" value="78.1K">
        <:figure label="2xx">77.0K</:figure>
        <:figure label="5xx">18</:figure>
        <:chart><svg id="m-chart"></svg></:chart>
        <:foot icon="hero-lock-closed">LAN only</:foot>
      </.metric_card>
      """)

    assert text(doc, "#m.hl-metric > .hl-metric-head > h3") == "Requests"

    assert doc |> find("#m .hl-figures > span > b") |> Enum.map(&LazyHTML.text/1) == [
             "77.0K",
             "18"
           ]

    assert text(doc, "#m .hl-figures > span:first-child") == "2xx77.0K"
    assert text(doc, "#m > .hl-metric-value") == "78.1K"
    assert count(doc, "#m > .hl-chart > #m-chart") == 1
    assert count(doc, "#m > .hl-metric-foot > span > .hero-lock-closed") == 1
    assert text(doc, "#m > .hl-metric-foot > span") == "LAN only"
  end

  test "metric_card leaves out the total and foot when not given" do
    assigns = %{}
    doc = parse(~H|<.metric_card id="m" title="CPU">
  <:chart><svg /></:chart>
</.metric_card>|)

    assert count(doc, "#m .hl-metric-value") == 0
    assert count(doc, "#m .hl-metric-foot") == 0
    assert count(doc, "#m .hl-figures") == 0
  end

  test "table_well renders a table on its well with numbers right-aligned and row ids" do
    assigns = %{rows: [%{port: 32_400, size: "17.4 GB"}, %{port: 32_469, size: "830 MB"}]}

    doc =
      parse(~H"""
      <.table_well
        id="ports"
        rows={@rows}
        row_id={&"port-#{&1.port}"}
        row_click={&JS.push("open", value: %{port: &1.port})}
      >
        <:col :let={p} label="Port" mono>{p.port}</:col>
        <:col :let={p} label="Size" num>{p.size}</:col>
        <:action :let={p}><button id={"remove-#{p.port}"}>Remove</button></:action>
      </.table_well>
      """)

    assert count(doc, ".hl-table-well > table.hl-table") == 1
    assert doc |> find("thead th") |> Enum.map(&LazyHTML.text/1) == ["Port", "Size", "Actions"]
    assert count(doc, "thead th.hl-num") == 1
    assert count(doc, "tbody#ports > tr") == 2
    assert count(doc, "tr#port-32400.cursor-pointer > td.hl-mono") == 1
    assert text(doc, "#port-32400 > td.hl-num") == "17.4 GB"
    assert count(doc, "#port-32400 td[phx-click]") == 2
    assert count(doc, "#port-32469 > td:last-child #remove-32469") == 1
  end

  describe "log_view" do
    test "shows what is shown, Follow and Refresh, then each line with its stream" do
      assigns = %{
        lines: [
          %Homelab.Docker.LogLine{stream: :stdout, text: "[ls.io-init] done."},
          %Homelab.Docker.LogLine{stream: :stderr, text: "Critical: libusb_init failed"}
        ]
      }

      doc =
        parse(~H"""
        <.log_view
          id="logs"
          summary="Last 200 lines · stdout and stderr"
          lines={@lines}
          follow={true}
          on_follow="toggle_follow_logs"
          on_refresh="refresh_logs"
          refreshing
        />
        """)

      assert text(doc, "#logs.hl-log > .hl-log-head > span:first-child") ==
               "Last 200 lines · stdout and stderr"

      assert attrs(doc, "#logs-follow.hl-switch", "aria-checked") == ["true"]
      assert attrs(doc, "#logs-follow", "phx-click") == ["toggle_follow_logs"]
      assert attrs(doc, "#logs-refresh", "phx-click") == ["refresh_logs"]
      assert count(doc, "#logs-refresh[disabled]") == 1

      body = "#logs > #logs-body.hl-log-body"
      assert attrs(doc, body, "phx-hook") |> hd() =~ "ScrollToEnd"
      assert count(doc, body <> " > .hl-log-line") == 2

      [stdout, stderr] = doc |> find(body <> " > .hl-log-line") |> Enum.to_list()
      assert LazyHTML.attribute(stdout, "data-stream") == []
      assert stdout |> LazyHTML.query(".hl-log-stream") |> LazyHTML.text() == ""
      assert stdout |> LazyHTML.query(".hl-log-text") |> LazyHTML.text() == "[ls.io-init] done."
      assert LazyHTML.attribute(stderr, "data-stream") == ["stderr"]
      assert stderr |> LazyHTML.query(".hl-log-stream") |> LazyHTML.text() == "err"
      assert stdout |> LazyHTML.query(".hl-log-time") |> Enum.count() == 0
    end

    test "shows a line's time when it has one, and no tools when none are wired" do
      assigns = %{lines: [%{stream: :stdout, text: "up", time: "Dec 15 22:15:01"}]}
      doc = parse(~H|<.log_view id="logs" summary="Last 200 lines" lines={@lines} />|)

      assert text(doc, "#logs .hl-log-line > .hl-log-time") == "Dec 15 22:15:01"
      assert count(doc, "#logs .hl-log-tools") == 0
      assert count(doc, "#logs-follow") == 0
      assert count(doc, "#logs-refresh") == 0
    end

    test "refuses a Follow switch that pushes nothing" do
      assigns = %{}

      assert_raise ArgumentError, ~r/needs on_follow/, fn ->
        rendered_to_string(~H|<.log_view id="logs" summary="s" lines={[]} follow={false} />|)
      end
    end
  end

  test "dialog is a labelled modal that cancels on Escape and on a click outside" do
    assigns = %{}

    doc =
      parse(~H"""
      <.dialog
        id="d"
        icon="hero-arrow-path"
        title="Recreate nextcloud?"
        sub="Data in volumes is left in place."
        on_cancel="close"
      >
        <p id="d-body-text">The app restarts briefly.</p>
        <:actions>
          <button id="d-cancel" class="hl-btn">Cancel</button>
          <button id="d-confirm" class="hl-btn hl-btn-primary">Recreate now</button>
        </:actions>
      </.dialog>
      """)

    assert attrs(doc, "#d.hl-overlay.fixed", "phx-window-keydown") == ["close"]
    assert attrs(doc, "#d", "phx-key") == ["escape"]

    panel = "#d > #d-panel.hl-dialog"
    assert attrs(doc, panel, "role") == ["dialog"]
    assert attrs(doc, panel, "aria-modal") == ["true"]
    assert attrs(doc, panel, "aria-labelledby") == ["d-title"]
    assert attrs(doc, panel, "phx-click-away") == ["close"]

    assert count(doc, "#d-panel > .hl-dialog-head > .hl-tile.hl-tile-lg.hl-primary") == 1
    assert text(doc, "#d-panel .hl-dialog-head h3#d-title") == "Recreate nextcloud?"

    assert text(doc, "#d-panel .hl-dialog-head p.hl-subtle") ==
             "Data in volumes is left in place."

    assert count(doc, "#d-panel > .hl-dialog-body > #d-body-text") == 1
    assert count(doc, "#d-panel > .hl-dialog-foot > #d-cancel + #d-confirm") == 1
  end

  test "segmented marks the selected option and passes option attributes through" do
    assigns = %{}

    doc =
      parse(~H"""
      <.segmented id="range" label="Time range">
        <:option
          :for={r <- ~w(30m 3h 24h)}
          id={"range-#{r}"}
          selected={r == "3h"}
          phx-click="range"
          phx-value-range={r}
        >
          {r}
        </:option>
      </.segmented>
      <.segmented id="dest" label="Destination" hang>
        <:option selected>Local disk</:option>
      </.segmented>
      """)

    assert attrs(doc, "#range.hl-seg", "role") == ["tablist"]
    assert attrs(doc, "#range", "aria-label") == ["Time range"]
    assert attrs(doc, "#range > button.hl-tab", "aria-selected") == ["false", "true", "false"]
    assert attrs(doc, "#range > button.hl-tab", "role") == ["tab", "tab", "tab"]
    assert attrs(doc, "#range-24h", "phx-value-range") == ["24h"]
    assert attrs(doc, "#range-24h", "phx-click") == ["range"]
    assert count(doc, "#range.hl-seg-hang") == 0
    assert count(doc, "#dest.hl-seg.hl-seg-hang") == 1
  end

  test "tile holds one icon at its size and tone" do
    assigns = %{}

    doc =
      parse(~H"""
      <.tile id="small" icon="hero-cube" />
      <.tile id="large" icon="hero-trash" size="lg" tone="primary" />
      """)

    assert classes(doc, "#small") == [["hl-tile"]]
    assert count(doc, "#small > .hero-cube.hl-icon.size-4") == 1
    assert count(doc, "#large.hl-tile.hl-tile-lg.hl-primary > .hero-trash.size-5") == 1
  end

  test "logo_mark draws the parcel's five faces at its size, hidden from readers" do
    assigns = %{}
    doc = parse(~H|<.logo_mark size={24} />|)

    assert attrs(doc, "svg.hl-mark", "aria-hidden") == ["true"]
    assert attrs(doc, "svg.hl-mark", "width") == ["24"]
    assert count(doc, "svg.hl-mark > path") == 5
  end
end
