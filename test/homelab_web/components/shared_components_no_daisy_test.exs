defmodule HomelabWeb.SharedComponentsNoDaisyTest do
  @moduledoc """
  The components every page shares render the design system and no daisyUI, in each of their
  states: the core components, the app layout's sidebar, the deployment status pills and
  re-run button, and the charts.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias Homelab.Deployments.{Deployment, Release, ReleaseStep}
  alias HomelabWeb.{ChartComponents, CoreComponents, DaisyClasses, Layouts}
  alias HomelabWeb.DeploymentLive.Components, as: DeploymentComponents
  alias Phoenix.LiveView.{JS, LiveStream}

  defp html(rendered) when is_binary(rendered), do: rendered
  defp html(rendered), do: rendered_to_string(rendered)

  defp doc(rendered), do: rendered |> html() |> LazyHTML.from_fragment()
  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()
  defp attrs(doc, selector, name), do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp classes(doc, selector) do
    doc |> attrs(selector, "class") |> Enum.flat_map(&String.split/1)
  end

  defp refute_daisy(rendered) do
    assert DaisyClasses.find(html(rendered)) == []
  end

  defp inner(text), do: [%{__slot__: :inner_block, inner_block: fn _, _ -> text end}]

  describe "DaisyClasses.find/1" do
    test "reports daisyUI classes and utilities on daisyUI colour names, with their variants" do
      html = """
      <div class="btn btn-primary hl-btn">
        <span class="hover:text-base-content/70 md:bg-neutral border-accent/10"></span>
        <span class="text-info-content bg-[var(--color-base-content)] !table-zebra"></span>
      </div>
      """

      assert DaisyClasses.find(html) == [
               "btn",
               "btn-primary",
               "hover:text-base-content/70",
               "md:bg-neutral",
               "border-accent/10",
               "text-info-content",
               "bg-[var(--color-base-content)]",
               "!table-zebra"
             ]
    end

    test "leaves design-system classes, tokens and words outside class attributes alone" do
      html = """
      <label id="table" class="hl-btn hl-btn-secondary hl-field text-primary-content
        bg-base-200 text-error bg-error/10 text-ink-muted border-line
        text-[color:var(--ink)] [&amp;:hover]:text-ink">label input select table</label>
      """

      assert DaisyClasses.find(html) == []
    end

    test "matches whole tokens only" do
      assert DaisyClasses.find(~s(<p class="tablet labels btn-x hero-x-mark"></p>)) == []
      assert DaisyClasses.find(~s(<p class="table"></p>)) == ["table"]
    end
  end

  describe "input/1" do
    @text_types ~w(text email password number search tel url date datetime-local month week time color file)

    for type <- @text_types do
      test "#{type} is an hl-input in an hl-field, with and without errors" do
        assigns = %{type: unquote(type)}

        clean = ~H"""
        <CoreComponents.input id="f" name="f" type={@type} value="" label="Field" />
        """

        failing = ~H"""
        <CoreComponents.input id="f" name="f" type={@type} value="" label="Field" errors={["bad"]} />
        """

        refute_daisy(clean)
        refute_daisy(failing)

        clean = doc(clean)
        assert count(clean, "label.hl-field > input#f.hl-input") == 1
        assert count(clean, "#f:not([aria-invalid])") == 1

        failing = doc(failing)
        assert attrs(failing, "#f", "aria-invalid") == ["true"]
        assert count(failing, "p.text-error-text > .hero-exclamation-circle") == 1
      end
    end

    test "hidden renders the bare input" do
      assigns = %{}
      rendered = ~H|<CoreComponents.input id="h" name="h" type="hidden" value="x" />|

      refute_daisy(rendered)
      assert count(doc(rendered), "input#h[type=hidden][value=x]") == 1
    end

    test "select, single and multiple, with a prompt and with errors" do
      assigns = %{options: [Local: "local", S3: "s3"]}

      single = ~H"""
      <CoreComponents.input
        id="s"
        name="s"
        type="select"
        value="s3"
        label="Kind"
        options={@options}
        prompt="Choose"
      />
      """

      multiple = ~H"""
      <CoreComponents.input
        id="m"
        name="m"
        type="select"
        value={["s3"]}
        options={@options}
        multiple
        errors={["bad"]}
      />
      """

      refute_daisy(single)
      refute_daisy(multiple)

      single = doc(single)
      assert count(single, "label.hl-field > select#s.hl-input") == 1
      assert count(single, "#s option[selected][value=s3]") == 1

      multiple = doc(multiple)
      assert attrs(multiple, "#m", "aria-invalid") == ["true"]
      assert "h-auto" in classes(multiple, "#m")
    end

    test "textarea, with and without errors" do
      assigns = %{}

      clean = ~H|<CoreComponents.input id="t" name="t" type="textarea" value="x" label="Notes" />|

      failing = ~H"""
      <CoreComponents.input id="t" name="t" type="textarea" value="" errors={["too long"]} />
      """

      refute_daisy(clean)
      refute_daisy(failing)

      assert count(doc(clean), "label.hl-field > textarea#t.hl-input") == 1
      assert attrs(doc(failing), "#t", "aria-invalid") == ["true"]
    end

    test "checkbox is a switch that follows the checkbox, on, off, disabled and with errors" do
      assigns = %{}

      on = ~H|<CoreComponents.input id="c" name="c" type="checkbox" value={true} label="On" />|
      off = ~H|<CoreComponents.input id="c" name="c" type="checkbox" value={false} label="Off" />|

      disabled = ~H"""
      <CoreComponents.input id="c" name="c" type="checkbox" value={false} label="Off" disabled />
      """

      failing = ~H"""
      <CoreComponents.input id="c" name="c" type="checkbox" value={false} errors={["must"]} />
      """

      for rendered <- [on, off, disabled, failing], do: refute_daisy(rendered)

      on = doc(on)
      assert count(on, ~s(input[type=hidden][name=c][value=false])) == 1
      assert count(on, ~s(input#c[type=checkbox][role=switch][value=true][checked].peer)) == 1
      assert count(on, "input#c + span.hl-switch[aria-hidden=true]") == 1
      assert "peer-checked:bg-primary" in classes(on, "span.hl-switch")

      assert count(doc(off), "input#c:not([checked])") == 1
      assert count(doc(disabled), "input#c[disabled]") == 1
      assert attrs(doc(failing), "#c", "aria-invalid") == ["true"]
    end

    test "a checkbox given its own class is drawn by that class alone" do
      assigns = %{}

      rendered = ~H"""
      <CoreComponents.input id="c" name="c" type="checkbox" value={true} class="my-box" />
      """

      rendered = doc(rendered)
      assert count(rendered, "input#c.my-box:not([role])") == 1
      assert count(rendered, ".hl-switch") == 0
    end
  end

  describe "secret_input/1" do
    test "the reveal button, masked and revealed" do
      assigns = %{}

      for revealed <- [false, true] do
        assigns = Map.put(assigns, :revealed, revealed)

        rendered = ~H"""
        <CoreComponents.secret_input
          id="sec"
          name="sec"
          value="x"
          secret
          revealed={@revealed}
          toggle="toggle"
          toggle_value="1"
          class="hl-input"
        />
        """

        refute_daisy(rendered)
        assert "text-ink-faint" in classes(doc(rendered), "button")
      end
    end
  end

  describe "flash/1" do
    test "info is a toast with a check in the success tone, announced politely" do
      rendered =
        render_component(&CoreComponents.flash/1, %{kind: :info, inner_block: inner("Saved.")})

      refute_daisy(rendered)

      rendered = doc(rendered)
      assert count(rendered, "#flash-info[role=status] > .hl-toast") == 1
      assert count(rendered, ".hl-toast .text-success-text > .hero-check-circle") == 1
      assert count(rendered, ".hl-toast > button.hl-btn.hl-btn-icon[aria-label=close]") == 1
    end

    test "error is a toast in the error tone, announced as an alert, with its title" do
      rendered =
        render_component(&CoreComponents.flash/1, %{
          kind: :error,
          title: "Something went wrong!",
          inner_block: inner("Backup not found.")
        })

      refute_daisy(rendered)

      rendered = doc(rendered)
      assert count(rendered, "#flash-error[role=alert] > .hl-toast") == 1
      assert count(rendered, ".hl-toast .text-error-text > .hero-exclamation-circle") == 1
      assert rendered |> LazyHTML.query(".hl-toast p.font-semibold") |> LazyHTML.text() =~ "wrong"
    end

    test "the flash group, with both kinds and the connection errors" do
      assigns = %{}

      rendered = ~H|<Layouts.flash_group flash={%{"info" => "Saved.", "error" => "Failed."}} />|

      refute_daisy(rendered)

      for id <- ~w(flash-info flash-error client-error server-error) do
        assert count(doc(rendered), "##{id} > .hl-toast") == 1
      end
    end
  end

  describe "button/1" do
    test "every variant and form is an hl-btn" do
      assigns = %{}

      default = ~H|<CoreComponents.button>Go</CoreComponents.button>|
      primary = ~H|<CoreComponents.button variant="primary">Go</CoreComponents.button>|
      link = ~H|<CoreComponents.button navigate="/">Home</CoreComponents.button>|
      loading = ~H|<CoreComponents.button id="b" label="Save" type="submit" />|

      for rendered <- [default, primary, link, loading], do: refute_daisy(rendered)

      assert classes(doc(default), "button") == ["hl-btn", "hl-btn-secondary"]
      assert classes(doc(primary), "button") == ["hl-btn", "hl-btn-primary"]
      assert classes(doc(link), "a") == ["hl-btn", "hl-btn-secondary"]
      assert count(doc(loading), "button#b.hl-btn[phx-hook=ButtonLoading]") == 1
    end
  end

  describe "header/1" do
    test "with and without its subtitle and actions" do
      assigns = %{}

      bare = ~H|<CoreComponents.header>Title</CoreComponents.header>|

      full = ~H"""
      <CoreComponents.header>
        Title
        <:subtitle>Sub</:subtitle>
        <:actions><button class="hl-btn">Act</button></:actions>
      </CoreComponents.header>
      """

      refute_daisy(bare)
      refute_daisy(full)
      assert count(doc(full), "header p.text-ink-muted") == 1
    end
  end

  describe "table/1" do
    test "is a table well, with a list, row clicks, actions and a stream" do
      assigns = %{
        rows: [%{id: 1, name: "plex"}, %{id: 2, name: "sonarr"}],
        stream: LiveStream.new(:apps, 0, [%{id: 3, name: "gitea"}], [])
      }

      plain = ~H"""
      <CoreComponents.table
        id="apps"
        rows={@rows}
        row_id={&"app-#{&1.id}"}
        row_click={&JS.push("open", value: %{id: &1.id})}
      >
        <:col :let={app} label="Name">{app.name}</:col>
        <:action :let={app}><button class="hl-btn hl-btn-sm">Edit {app.name}</button></:action>
      </CoreComponents.table>
      """

      streamed = ~H"""
      <CoreComponents.table id="streamed" rows={@stream}>
        <:col :let={{_id, app}} label="Name">{app.name}</:col>
      </CoreComponents.table>
      """

      refute_daisy(plain)
      refute_daisy(streamed)

      plain = doc(plain)
      assert count(plain, ".hl-table-well > table.hl-table > tbody#apps > tr") == 2
      assert count(plain, "tr#app-1.cursor-pointer td[phx-click]") == 1
      assert count(plain, "thead .sr-only") == 1

      assert attrs(doc(streamed), "tbody#streamed", "phx-update") == ["stream"]
    end
  end

  describe "list/1" do
    test "renders key-value rows" do
      assigns = %{}

      rendered = ~H"""
      <CoreComponents.list>
        <:item title="Image">plex:1.42</:item>
        <:item title="Restart">Unless stopped</:item>
      </CoreComponents.list>
      """

      refute_daisy(rendered)
      rendered = doc(rendered)
      assert count(rendered, "ul.hl-kv > li.hl-kv-row") == 2
      assert rendered |> LazyHTML.query("li .hl-kv-key") |> LazyHTML.text() =~ "Image"
    end
  end

  describe "the app layout" do
    test "the sidebar, with spaces, a signed-in user and notifications of every severity" do
      assigns = %{
        tenants: [%{id: 1, name: "Media"}],
        user: %{name: "Admin", email: "admin@example.com"},
        notifications:
          for {severity, i} <- Enum.with_index(~w(error warning success info)) do
            %{id: i, severity: severity, title: "N#{i}", body: "Body", read_at: nil}
          end
      }

      rendered = ~H"""
      <Layouts.app
        flash={%{"info" => "Saved."}}
        page_title="Dashboard"
        tenants={@tenants}
        current_user={@user}
        notifications={@notifications}
        notification_count={4}
        system_status={:monitor_not_running}
      >
        <p>body</p>
      </Layouts.app>
      """

      refute_daisy(rendered)
      assert count(doc(rendered), "#notif-dropdown .hl-dot") == 4
    end
  end

  describe "deployment components" do
    # The tone each status had before the pills moved onto the design system.
    @tones %{
      running: "hl-success",
      completed: "hl-success",
      deploying: "hl-info",
      planning: "hl-info",
      provisioning: "hl-info",
      pending: "hl-warning",
      rolling_back: "hl-warning",
      compensating: "hl-warning",
      failed: "hl-error",
      removing: "hl-error",
      rollback_failed: "hl-error",
      compensation_failed: "hl-error"
    }

    test "status_pill is the design system's pill in each status's tone" do
      statuses =
        [Deployment, Release, ReleaseStep]
        |> Enum.flat_map(&Ecto.Enum.values(&1, :status))
        |> Enum.uniq()

      for status <- statuses do
        rendered = render_component(&DeploymentComponents.status_pill/1, %{status: status})
        refute_daisy(rendered)

        rendered = doc(rendered)
        assert count(rendered, "span.hl-pill > span.hl-dot") == 1

        tone = classes(rendered, ".hl-pill") -- ["hl-pill"]
        assert tone == List.wrap(@tones[status]), "#{status} has tone #{inspect(tone)}"

        assert LazyHTML.text(rendered) =~ DeploymentComponents.format_status(status)
      end
    end

    test "redeploy_button is the primary button, idle and while a release runs" do
      running = %Release{
        status: :provisioning,
        steps: [
          %ReleaseStep{type: :app_container, status: :completed, position: 1},
          %ReleaseStep{type: :await_health, status: :running, position: 2}
        ]
      }

      for {release, state} <- [{nil, ":not([disabled])"}, {running, "[disabled]"}] do
        rendered =
          render_component(&DeploymentComponents.redeploy_button/1, %{
            id: "redeploy",
            release: release,
            size: "h-9 px-4 text-sm"
          })

        refute_daisy(rendered)

        rendered = doc(rendered)
        assert count(rendered, "button#redeploy.hl-btn.hl-btn-primary[phx-click=redeploy]") == 1
        assert count(rendered, "#redeploy#{state}") == 1
      end
    end
  end

  describe "charts" do
    test "sparkline and area chart, with and without data, in every colour" do
      for color <- ~w(primary info success warning error other), points <- [[], [1, 3, 2]] do
        spark = render_component(&ChartComponents.sparkline/1, %{points: points, color: color})

        area =
          render_component(&ChartComponents.area_chart/1, %{
            series: points,
            label: "CPU",
            color: color
          })

        refute_daisy(spark)
        refute_daisy(area)
      end
    end

    test "the headline figure takes the tone's text colour; the marks take the tone" do
      area =
        render_component(&ChartComponents.area_chart/1, %{
          series: [1, 2],
          label: "CPU",
          color: "error"
        })
        |> doc()

      assert "text-error-text" in classes(area, "p.text-2xl")
      assert "text-error" in classes(area, "svg")
    end
  end
end
