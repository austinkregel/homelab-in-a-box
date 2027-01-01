defmodule HomelabWeb.DeployWizardRedesignTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias HomelabWeb.DaisyClasses

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)
    Homelab.Settings.set("forward_auth_address", "http://authelia:9091/api/verify")

    prev_registries = Application.get_env(:homelab, :registries)
    Application.put_env(:homelab, :registries, [HomelabWeb.CatalogStubRegistry])
    on_exit(fn -> restore_env(:registries, prev_registries) end)

    tenant = insert(:tenant, name: "Production", slug: "prod")

    template =
      insert(:app_template,
        name: "Gitea",
        slug: "gitea",
        image: "gitea/gitea:1.23",
        exposure_mode: :public,
        default_env: %{"USER_UID" => "1000"},
        required_env: ["GITEA_SECRET_KEY"],
        ports: [
          %{
            "internal" => "3000",
            "external" => "",
            "description" => "Web UI",
            "role" => "web",
            "optional" => false,
            "published" => false
          },
          %{
            "internal" => "22",
            "external" => "2222",
            "description" => "SSH",
            "role" => "ssh",
            "optional" => false,
            "published" => true
          }
        ],
        volumes: [%{"container_path" => "/data", "description" => "Repositories"}]
      )

    %{tenant: tenant, template: template}
  end

  defp restore_env(key, nil), do: Application.delete_env(:homelab, key)
  defp restore_env(key, value), do: Application.put_env(:homelab, key, value)

  defp assert_no_daisy(html), do: assert(DaisyClasses.find(html) == [])

  defp current_step(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("#wizard-steps [aria-current=step] .hl-stepper-label")
    |> LazyHTML.text()
  end

  # Waits for the wizard's discovery, which runs as the page's async task, and returns the
  # page as rendered once the page has handled its result.
  defp settle_discovery(view), do: render_async(view, ExUnit.configuration()[:timeout])

  # Network step with a space and a domain chosen, then on to the given step.
  defp walk_to(conn, template, tenant, step, network \\ %{}) do
    {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

    view
    |> form(
      "#network-form",
      %{
        "network" =>
          Map.merge(
            %{"tenant_id" => to_string(tenant.id), "domain" => "git.example.com"},
            network
          )
      }
    )
    |> render_change()

    view |> element("#wizard-next") |> render_click()
    if step == "review", do: view |> element("#wizard-next") |> render_click()
    view
  end

  describe "frame" do
    test "the type step has the page header, the stepper on Type, and only Cancel in the footer",
         %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/deploy/new")

      assert_no_daisy(html)
      assert has_element?(view, "#wizard-header h1", "New deployment")
      assert has_element?(view, "ol#wizard-steps[aria-label='Deployment steps']")
      assert current_step(view) == "Type"
      refute has_element?(view, "#wizard-steps a")
      refute has_element?(view, "#wizard-view-mode")

      assert has_element?(view, "#wizard-footer #wizard-cancel[href='/catalog']")
      refute has_element?(view, "#wizard-back")
      refute has_element?(view, "#wizard-next")
      refute has_element?(view, "#wizard-deploy")
    end

    test "each step marks its own place in the stepper and gets its own forward button",
         %{conn: conn, template: template, tenant: tenant} do
      {:ok, view, html} = live(conn, ~p"/deploy/new?step=app&type=container")
      assert_no_daisy(html)
      assert current_step(view) == "Application"
      assert has_element?(view, "#wizard-back")
      refute has_element?(view, "#wizard-next")

      {:ok, view, html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")
      assert_no_daisy(html)
      assert current_step(view) == "Network"
      assert has_element?(view, "#wizard-next[phx-value-step=config]", "Next: Configure")
      assert has_element?(view, "#wizard-view-mode [aria-selected=true]", "Form")

      view = walk_to(conn, template, tenant, "config")
      assert_no_daisy(render(view))
      assert current_step(view) == "Configure"
      assert has_element?(view, "#wizard-next[phx-value-step=review]", "Next: Review")

      view |> element("#wizard-next") |> render_click()
      assert_no_daisy(render(view))
      assert current_step(view) == "Review"
      assert has_element?(view, "#wizard-deploy[type=submit][form=deploy-review-form]", "Deploy")
      refute has_element?(view, "#wizard-next")
    end

    test "the footer summarises the choices so far", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      view = walk_to(conn, template, tenant, "config")

      assert has_element?(view, "#wizard-summary b", "Container")
      assert has_element?(view, "#wizard-summary", "Gitea · Production · git.example.com")
    end
  end

  describe "type step" do
    test "lists the three deployment types, each chosen by its own button", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new")

      for {type, title} <- [
            {"container", "Container"},
            {"compose", "Compose project"},
            {"stack", "Swarm stack"}
          ] do
        assert has_element?(view, "#wizard-type-#{type}", title)
        assert has_element?(view, "#wizard-type-#{type} [phx-click=select_type]", "Choose")
      end

      view |> element("#wizard-type-compose button") |> render_click()
      assert has_element?(view, "#compose-form")
      assert has_element?(view, "#wizard-parse[form=compose-form]", "Parse & continue")
    end
  end

  describe "application step" do
    test "registry search shows its loading row, then its results", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      html = view |> form("#wizard-search-form", %{"query" => "redis"}) |> render_submit()
      assert_no_daisy(html)

      assert html
             |> LazyHTML.from_document()
             |> LazyHTML.query("#wizard-search-loading")
             |> Enum.count() == 1

      html = render_async(view)
      assert_no_daisy(html)
      refute has_element?(view, "#wizard-search-loading")
      assert has_element?(view, "#wizard-search-results", "2 results")
      assert has_element?(view, "#wizard-result-0", "Redis")
      assert has_element?(view, "#wizard-result-0", "library · In-memory data store")
      assert has_element?(view, "#wizard-result-1 [phx-click=select_entry]", "Select")
    end

    test "the catalog shows its loading state when asked to load", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      assert has_element?(view, "#wizard-catalog [phx-click=load_curated]", "Load catalog")

      html = view |> element("#wizard-catalog [phx-click=load_curated]") |> render_click()
      assert_no_daisy(html)

      assert html
             |> LazyHTML.from_document()
             |> LazyHTML.query("#wizard-catalog-loading")
             |> Enum.count() == 1

      render_async(view)
    end

    test "a compose file that does not parse shows the error under the form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=compose")

      html =
        view
        |> form("#compose-form", %{"compose_yaml" => "{{invalid yaml!!"})
        |> render_submit()

      assert_no_daisy(html)
      assert has_element?(view, "#wizard-compose-error[role=alert]", "Failed to parse")
    end
  end

  describe "network step" do
    test "placement, domain preview and the access choices", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      assert has_element?(view, "#wizard-placement #tenant-select")
      assert has_element?(view, "#wizard-domain input[name='network[domain]']")
      assert has_element?(view, "#wizard-access-proxy", "Selected")
      assert has_element?(view, "#wizard-auth-public", "Selected")

      html =
        view
        |> form("#network-form", %{"network" => %{"domain" => "a.example.com, b.example.com"}})
        |> render_change()

      assert_no_daisy(html)
      assert has_element?(view, "#wizard-domain-preview .hl-tag", "a.example.com")
      assert has_element?(view, "#wizard-domain-preview .hl-tag", "b.example.com")
    end

    test "every access choice selects itself and shows its note", %{
      conn: conn,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      for {access, note} <- [
            {"host", "#wizard-access-host-note"},
            {"host_network", "#wizard-access-host-network-note"},
            {"internal", "#wizard-access-internal-note"}
          ] do
        html = view |> element("#wizard-access-#{access} button") |> render_click()
        assert_no_daisy(html)
        assert has_element?(view, "#wizard-access-#{access}", "Selected")
        refute has_element?(view, "#wizard-access-proxy", "Selected")
        assert has_element?(view, note)
        refute has_element?(view, "#wizard-auth")
        refute has_element?(view, "#wizard-domain")
      end
    end

    test "each auth choice selects itself", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      for auth <- ~w(sso_protected private public) do
        html = view |> element("#wizard-auth-#{auth} button") |> render_click()
        assert_no_daisy(html)
        assert has_element?(view, "#wizard-auth-#{auth}", "Selected")
      end

      assert has_element?(view, "#wizard-auth-private", "LAN only")
    end

    test "with nothing to share a network with, the select explains why", %{
      conn: conn,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      assert has_element?(
               view,
               "#wizard-netns",
               "Nothing in this space can share its network yet"
             )
    end
  end

  describe "configure step" do
    test "ports, volumes and variables are tables with one row each", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      view = walk_to(conn, template, tenant, "config")
      html = settle_discovery(view)

      assert_no_daisy(html)

      assert has_element?(
               view,
               "#wizard-ports-rows #wizard-port-0 input[name='ports[0][internal]']"
             )

      assert has_element?(
               view,
               "#wizard-ports-rows #wizard-port-1 input[name='ports[1][internal]']"
             )

      assert has_element?(view, "#wizard-port-0 [phx-click=remove_port][phx-value-index='0']")

      assert has_element?(
               view,
               "#wizard-volumes-rows #wizard-volume-0 select[name='volumes[0][kind]']"
             )

      assert has_element?(
               view,
               "#wizard-volume-0 input[name='volumes[0][read_only]'][role=switch]"
             )

      assert has_element?(view, "#wizard-env-rows input[name='env[0][key]']")
      assert has_element?(view, "#wizard-env", "2 variables · 2 secrets")
    end

    test "behind the proxy, each port has a publish switch and a host port", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      view = walk_to(conn, template, tenant, "config")

      assert has_element?(view, "#wizard-ports th", "Publish on host")
      assert has_element?(view, "#wizard-ports th", "Host port")

      assert has_element?(
               view,
               "#wizard-port-1 input[type=checkbox][name='ports[1][published]'][checked]"
             )

      refute has_element?(
               view,
               "#wizard-port-0 input[type=checkbox][name='ports[0][published]'][checked]"
             )
    end

    test "on a protected app the routed port cannot be published", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> form("#network-form", %{
        "network" => %{"tenant_id" => to_string(tenant.id), "domain" => "git.example.com"}
      })
      |> render_change()

      view |> element("#wizard-auth-sso_protected button") |> render_click()
      view |> element("#wizard-next") |> render_click()

      assert has_element?(
               view,
               "#wizard-port-0 input[type=checkbox][name='ports[0][published]'][disabled]"
             )

      assert has_element?(
               view,
               "#wizard-port-0",
               "Routed — reached through the proxy's access check"
             )
    end

    test "with host ports access there is no publish switch, only the host port", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> form("#network-form", %{"network" => %{"tenant_id" => to_string(tenant.id)}})
      |> render_change()

      view |> element("#wizard-access-host button") |> render_click()
      view |> element("#wizard-next") |> render_click()

      assert_no_daisy(render(view))
      refute has_element?(view, "#wizard-ports th", "Publish on host")
      assert has_element?(view, "#wizard-ports th", "Host port")

      assert has_element?(
               view,
               "#wizard-port-0 input[type=hidden][name='ports[0][published]'][value=true]"
             )
    end

    test "every volume kind renders its own source control", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      view = walk_to(conn, template, tenant, "config")

      assert has_element?(view, "#wizard-volume-0 .hl-mono", "homelab-prod-gitea-data")

      for {kind, selector} <- [
            {"shared", "select[name='volumes[0][source]'][required]"},
            {"bind", "input[name='volumes[0][source]'][type=text]"}
          ] do
        html =
          view
          |> form("#config-form", %{
            "volumes" => %{"0" => %{"kind" => kind, "container_path" => "/data"}}
          })
          |> render_change()

        assert_no_daisy(html)
        assert has_element?(view, "#wizard-volume-0 #{selector}")
      end
    end

    test "discovery shows its badge and the skeleton until rows arrive", %{
      conn: conn,
      tenant: tenant
    } do
      bare =
        insert(:app_template,
          name: "Bare",
          slug: "bare",
          image: "bare:1",
          default_env: %{},
          ports: [],
          volumes: []
        )

      view = walk_to(conn, bare, tenant, "config")

      # Settle the real discovery task first, then put the page back into its first stage.
      settle_discovery(view)
      send(view.pid, {:enrichment_progress, "inspecting"})
      _ = :sys.get_state(view.pid)
      html = render(view)

      assert_no_daisy(html)
      assert has_element?(view, "#wizard-ports", "Scanning image...")
      assert has_element?(view, "#wizard-ports .hl-table-well.animate-pulse")
      assert has_element?(view, "#wizard-discovering", "Discovering…")

      send(view.pid, {:enrichment_progress, "merging"})
      _ = :sys.get_state(view.pid)
      assert has_element?(view, "#wizard-ports", "Discovered")
      refute has_element?(view, "#wizard-ports .animate-pulse")
    end

    test "with no variables the section says so", %{conn: conn, tenant: tenant} do
      bare =
        insert(:app_template,
          name: "Bare",
          slug: "bare",
          image: "bare:1",
          default_env: %{},
          ports: [],
          volumes: []
        )

      view = walk_to(conn, bare, tenant, "config")
      settle_discovery(view)

      assert has_element?(view, "#wizard-env-empty", "No environment variables configured yet.")
      assert has_element?(view, "#wizard-companion-add")
    end
  end

  describe "review step" do
    test "summarises the app, network and data in cards", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      view = walk_to(conn, template, tenant, "review")
      html = render(view)

      assert_no_daisy(html)
      assert has_element?(view, "#wizard-review-app", "Gitea")
      assert has_element?(view, "#wizard-review-app .hl-mono", "gitea/gitea:1.23")
      assert has_element?(view, "#wizard-review-app", "Production")
      assert has_element?(view, "#wizard-review-network .hl-kv-aside", "Reverse proxy")
      assert has_element?(view, "#wizard-review-network .hl-mono", "git.example.com")
      assert has_element?(view, "#wizard-review-network", "None")
      assert has_element?(view, "#wizard-review-data .hl-kv-aside", "1 volume")
      assert has_element?(view, "#wizard-review-ports", "3000 (Web), 2222:22 (SSH)")
      assert has_element?(view, "#wizard-review-volume-0", "/data")
      assert has_element?(view, "#wizard-review-volume-0 .hl-mono", "homelab-prod-gitea-data")
    end

    test "variables are a table, secrets masked until shown", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      view = walk_to(conn, template, tenant, "config")
      settle_discovery(view)
      view |> element("[role=switch][aria-label='USER_UID is secret']") |> render_click()
      render_click(view, "go_step", %{"step" => "review"})

      assert has_element?(view, "#wizard-review-env", "2 variables · 1 secret")
      assert has_element?(view, "#wizard-review-env-rows td.hl-mono", "GITEA_SECRET_KEY")
      assert has_element?(view, "#wizard-review-env-rows td.hl-mono", "USER_UID")

      # Only the secret has a show button; the plain value is shown as it is.
      assert has_element?(view, "#wizard-review-env-rows .hl-mono", "1000")
      assert has_element?(view, "#wizard-review-env-rows .hl-mono", Homelab.SecretKeys.mask())

      assert has_element?(
               view,
               "#wizard-review-env-rows button[aria-pressed=false][aria-label='Show GITEA_SECRET_KEY']"
             )

      refute has_element?(view, "#wizard-review-env-rows button[aria-label='Show USER_UID']")

      view
      |> element("#wizard-review-env-rows button[phx-click=toggle_env_visibility]")
      |> render_click()

      assert has_element?(
               view,
               "#wizard-review-env-rows button[aria-pressed=true][aria-label='Hide GITEA_SECRET_KEY']"
             )

      refute has_element?(view, "#wizard-review-env-rows .hl-mono", Homelab.SecretKeys.mask())
    end

    test "the access row follows the auth choice, and host network shows its notice", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> form("#network-form", %{"network" => %{"tenant_id" => to_string(tenant.id)}})
      |> render_change()

      view |> element("#wizard-access-host_network button") |> render_click()
      view |> element("#wizard-next") |> render_click()
      view |> element("#wizard-next") |> render_click()

      assert_no_daisy(render(view))
      assert has_element?(view, "#wizard-review-network .hl-kv-aside", "Host network")
      refute has_element?(view, "#wizard-review-network", "Access")
      assert has_element?(view, "#wizard-review-host-network", "Host network")
    end

    test "the advanced settings sit outside the deploy form", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      view = walk_to(conn, template, tenant, "review")

      assert has_element?(view, "#wizard-step-review > #advanced-form #wizard-advanced")

      assert has_element?(
               view,
               "#advanced-form #wizard-kernel textarea[name='advanced[devices]']"
             )

      assert has_element?(view, "#advanced-form input[name='advanced[sticky]'][role=switch]")
      refute has_element?(view, "#deploy-review-form #advanced-form")
    end

    test "a failed deploy stays on review with its error", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:error, :connection_refused} end)
      |> stub(:stats, fn _id -> {:error, :not_found} end)
      |> stub(:logs, fn _id, _opts -> {:ok, []} end)
      |> stub(:list_services, fn -> {:ok, []} end)
      |> stub(:get_service, fn _id -> {:error, :not_found} end)

      view = walk_to(conn, template, tenant, "review")
      html = view |> form("#deploy-review-form") |> render_submit()

      assert_no_daisy(html)
      assert html =~ "Deployment failed"
      assert current_step(view) == "Review"
      assert has_element?(view, "#wizard-deploy")
    end
  end

  describe "visual mode" do
    test "shows the topology editor, the summary cards and the advanced settings", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      view = walk_to(conn, template, tenant, "config")

      html = view |> element("#wizard-view-mode button", "Visual") |> render_click()
      assert_no_daisy(html)

      refute has_element?(view, "#wizard-steps")
      assert has_element?(view, "#wizard-view-mode [aria-selected=true]", "Visual")
      assert has_element?(view, "#wizard-visual-space", "Production")
      assert has_element?(view, "#wizard-visual-config", "Ports")
      assert has_element?(view, "#wizard-visual #advanced-form")
      assert has_element?(view, "#visual-deploy-form.hidden")
      assert has_element?(view, "#wizard-deploy[form=visual-deploy-form]", "Deploy")
      refute has_element?(view, "#wizard-back")
    end
  end
end
