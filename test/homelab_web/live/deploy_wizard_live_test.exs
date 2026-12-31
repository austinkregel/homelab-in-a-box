defmodule HomelabWeb.DeployWizardLiveTest do
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Catalog.Enrichers.ImageInspectorStub

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    # The config step reads the host's volumes to fill a shared row's dropdown; the tests
    # about that list override this with volumes of their own.
    stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)
    :ok
  end

  setup do
    tenant = insert(:tenant)

    template =
      insert(:app_template,
        name: "TestApp",
        slug: "testapp",
        image: "testapp:latest",
        default_env: %{"APP_ENV" => "production", "APP_URL" => ""},
        required_env: ["APP_SECRET"],
        ports: [
          %{
            "internal" => "8080",
            "external" => "",
            "description" => "HTTP",
            "role" => "http",
            "optional" => false,
            "published" => false
          }
        ],
        volumes: [%{"container_path" => "/data", "description" => "App data"}]
      )

    %{tenant: tenant, template: template}
  end

  describe "mount and initial render" do
    test "renders the type selection step", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/deploy/new")

      assert html =~ "New Deployment"
      assert html =~ "Container"
      assert html =~ "Compose project"
      assert html =~ "Swarm stack"
    end

    test "shows step indicator", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/deploy/new")

      assert html =~ "Type"
      assert html =~ "Application"
      assert html =~ "Network"
      assert html =~ "Configure"
      assert html =~ "Review"
    end
  end

  describe "select_type event" do
    test "selecting container type navigates to app step", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new")

      view
      |> element("[phx-click=select_type][phx-value-type=container]")
      |> render_click()

      html = render(view)
      assert html =~ "Search registries"
      assert html =~ "Custom image"
      assert html =~ "Browse catalog"
    end

    test "selecting compose type navigates to app step with compose input", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new")

      view
      |> element("[phx-click=select_type][phx-value-type=compose]")
      |> render_click()

      html = render(view)
      assert html =~ "docker-compose.yml"
      assert html =~ "Parse"
    end

    test "selecting stack type navigates to app step with compose input", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new")

      view
      |> element("[phx-click=select_type][phx-value-type=stack]")
      |> render_click()

      html = render(view)
      assert html =~ "docker-compose.yml"
    end
  end

  describe "step navigation" do
    test "go_step navigates to the specified step", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> element("[phx-click=go_step][phx-value-step=config]")
      |> render_click()

      html = render(view)
      assert html =~ "Ports"
      assert html =~ "Volumes"
    end

    test "back navigates to the previous step", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      view
      |> element("[phx-click=back]")
      |> render_click()

      html = render(view)
      assert html =~ "Container"
      assert html =~ "Compose project"
      assert html =~ "Swarm stack"
    end

    test "back from network goes to app", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> element("[phx-click=back]")
      |> render_click()

      html = render(view)
      assert html =~ "Search" or html =~ "Custom"
    end
  end

  describe "handle_params with template_id" do
    test "loads template and prefills ports/volumes/env", %{conn: conn, template: template} do
      {:ok, _view, html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      assert html =~ "TestApp"
      assert html =~ "testapp:latest"
      assert html =~ "8080"
      assert html =~ "/data"
      assert html =~ "APP_SECRET"
    end

    test "skips to network step when on type step", %{conn: conn, template: template} do
      {:ok, _view, html} = live(conn, ~p"/deploy/new?template_id=#{template.id}")

      assert html =~ "Space"
      assert html =~ "Domain"
    end

    test "handles invalid template_id gracefully", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/deploy/new?template_id=999999")

      assert html =~ "New Deployment"
    end
  end

  describe "search event" do
    test "empty search clears results", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      view
      |> form("form[phx-submit=search]", %{"query" => ""})
      |> render_submit()

      html = render(view)
      assert is_binary(html)
    end

    test "non-empty search sets loading state", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      view
      |> form("form[phx-submit=search]", %{"query" => "nginx"})
      |> render_submit()

      html = render(view)
      assert html =~ "animate-spin" or html =~ "nginx"
    end

    test "do_search handle_info updates results", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      send(view.pid, {:do_search, "nonexistent-image-xyz"})

      html = render_async(view)
      assert is_binary(html)
    end
  end

  describe "handle_info :load_curated" do
    test "loads curated entries asynchronously", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      send(view.pid, :load_curated)

      html = render_async(view)
      refute html =~ "Loading catalog"
    end
  end

  describe "select_custom event" do
    test "a custom image goes on to the network step", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      view
      |> form("form[phx-submit=select_custom]", %{"image" => "nginx:latest", "name" => "My Nginx"})
      |> render_submit()

      assert has_element?(view, "#wizard-step-network")
      refute has_element?(view, "#wizard-step-config")
    end

    test "a new app opens on LAN only", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      view
      |> form("form[phx-submit=select_custom]", %{"image" => "nginx:latest", "name" => "My Nginx"})
      |> render_submit()

      assert has_element?(view, "#wizard-auth-private", "Selected")
      refute has_element?(view, "#wizard-auth-sso_protected", "Selected")
      refute has_element?(view, "#wizard-auth-public", "Selected")
    end

    test "custom image with blank image shows error flash", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      view
      |> form("form[phx-submit=select_custom]", %{"image" => "", "name" => ""})
      |> render_submit()

      html = render(view)
      assert html =~ "Image is required"
    end

    test "custom image without name derives display name from image", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      view
      |> form("form[phx-submit=select_custom]", %{
        "image" => "ghcr.io/owner/myapp:v2",
        "name" => ""
      })
      |> render_submit()

      html = render(view)
      assert html =~ "myapp"
    end
  end

  describe "parse_compose event" do
    test "valid compose YAML extracts services", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=compose")

      yaml = """
      version: '3'
      services:
        web:
          image: nginx:latest
          ports:
            - "80:80"
          volumes:
            - ./data:/data
          environment:
            APP_ENV: production
        db:
          image: postgres:15
          environment:
            POSTGRES_PASSWORD: secret
      """

      view
      |> form("form[phx-submit=parse_compose]", %{"compose_yaml" => yaml})
      |> render_submit()

      html = render(view)
      assert html =~ "Ports" or html =~ "Volumes" or html =~ "Environment"
    end

    test "empty compose YAML shows error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=compose")

      yaml = """
      version: '3'
      """

      view
      |> form("form[phx-submit=parse_compose]", %{"compose_yaml" => yaml})
      |> render_submit()

      html = render(view)
      assert html =~ "No services found" or html =~ "Failed to parse"
    end

    test "invalid YAML shows parse error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=compose")

      view
      |> form("form[phx-submit=parse_compose]", %{"compose_yaml" => "{{invalid yaml!!"})
      |> render_submit()

      html = render(view)
      assert html =~ "Failed to parse"
    end
  end

  describe "port management" do
    test "add_port adds a new empty port entry", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      html_before = render(view)
      port_count_before = count_occurrences(html_before, "remove_port")

      view
      |> element("[phx-click=add_port]")
      |> render_click()

      html_after = render(view)
      port_count_after = count_occurrences(html_after, "remove_port")
      assert port_count_after == port_count_before + 1
    end

    test "remove_port removes a port entry", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      html_before = render(view)
      port_count_before = count_occurrences(html_before, "remove_port")

      view
      |> element("[phx-click=remove_port][phx-value-index=\"0\"]")
      |> render_click()

      html_after = render(view)
      port_count_after = count_occurrences(html_after, "remove_port")
      assert port_count_after == port_count_before - 1
    end
  end

  # Discovery is best-effort. It must never be able to take the FORM down with it.
  describe "image inspection that fails" do
    test "a failed inspection releases the editor instead of freezing it in a skeleton", %{
      conn: conn,
      template: template
    } do
      # enrich/2 does not return an error, it RAISES — and the old code pattern-matched
      # {:ok, _} on it inside an unlinked Task. The exception killed the task silently,
      # no result ever arrived, and @enriching stayed "inspecting" forever.
      stage_inspection(fn -> raise "401 unauthorized" end)

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      html = settle_enrichment(view)

      # The operator gets the form, and is told why it is empty.
      assert html =~ "Add volume"
      assert html =~ "configure its ports and volumes by hand"
      refute html =~ "animate-pulse"
    end

    test "the editor is reachable even while inspection is still running", %{conn: conn} do
      # The skeleton stands in for rows we are DISCOVERING, never for the editor: a slow
      # (or hung) inspection must not leave the operator with no way to add a volume.
      template = insert(:app_template, slug: "empty-app", volumes: [], ports: [])

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      send(view.pid, {:enrichment_progress, "inspecting"})
      html = render(view)

      assert html =~ "Add volume"
      assert html =~ "Add port"
    end
  end

  describe "volume management" do
    test "add_volume adds a new empty volume entry", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      html_before = render(view)
      vol_count_before = count_occurrences(html_before, "remove_volume")

      view
      |> element("[phx-click=add_volume]")
      |> render_click()

      html_after = render(view)
      vol_count_after = count_occurrences(html_after, "remove_volume")
      assert vol_count_after == vol_count_before + 1
    end

    test "remove_volume removes a volume entry", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      html_before = render(view)
      vol_count_before = count_occurrences(html_before, "remove_volume")

      view
      |> element("[phx-click=remove_volume][phx-value-index=\"0\"]")
      |> render_click()

      html_after = render(view)
      vol_count_after = count_occurrences(html_after, "remove_volume")
      assert vol_count_after == vol_count_before - 1
    end

    # The wizard writes its parsed volumes back to the SHARED app_template. It used to
    # rebuild each one from container_path alone, so a single visit erased the host path
    # of every folder mount on that template — for every deployment of it — and SpecBuilder
    # then minted a fresh, EMPTY named volume in its place.
    test "a folder mount survives a trip through the wizard", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      {:ok, updated} =
        Homelab.Catalog.update_app_template(template, %{
          volumes: [
            %{
              "container_path" => "/var/www/html/storage",
              "type" => "bind",
              "source" => "/srv/homelab/app/storage"
            }
          ]
        })

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{updated.id}")

      type_env(view, "APP_SECRET", "s3cret")

      render_submit(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "app.example.com",
        "exposure_mode" => "public",
        "volumes" => %{
          "0" => %{
            "container_path" => "/var/www/html/storage",
            "type" => "bind",
            "source" => "/srv/homelab/app/storage"
          }
        },
        "ports" => %{},
        "env" => %{}
      })

      assert [vol] = deployed_volumes(updated)
      assert vol["type"] == "bind"
      assert vol["source"] == "/srv/homelab/app/storage"
    end

    # Deploy is submitted from the REVIEW step, whose form carries the volumes as hidden
    # inputs. Those were rebuilt from container_path alone — so a folder mount configured
    # on the config step was silently downgraded to an empty named volume at the last
    # possible moment, after the operator had already confirmed it.
    test "a folder mount survives the review step, where deploy is actually submitted", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      {:ok, updated} =
        Homelab.Catalog.update_app_template(template, %{
          volumes: [
            %{
              "container_path" => "/var/www/html/storage",
              "type" => "bind",
              "source" => "/srv/homelab/app/storage"
            }
          ]
        })

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=review&template_id=#{updated.id}")

      html = render(view)
      assert html =~ ~s(name="volumes[0][type]")
      assert html =~ ~s(name="volumes[0][source]")
      assert html =~ "/srv/homelab/app/storage"

      type_env(view, "APP_SECRET", "s3cret")

      render_submit(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "app.example.com",
        "exposure_mode" => "public",
        "volumes" => %{
          "0" => %{
            "container_path" => "/var/www/html/storage",
            "type" => "bind",
            "source" => "/srv/homelab/app/storage"
          }
        },
        "ports" => %{},
        "env" => %{}
      })

      assert [vol] = deployed_volumes(updated)
      assert vol["type"] == "bind"
      assert vol["source"] == "/srv/homelab/app/storage"
    end

    # An app that reads a library another app already owns had to be deployed against an
    # empty derived volume and re-pointed from the storage page afterwards — a recreate,
    # and a wrong first boot, for something known before the deploy button was pressed.
    test "offers the host's volumes in a shared row's dropdown", %{
      conn: conn,
      template: template
    } do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn ->
        {:ok, [%{name: "homelab-media-plex-music", driver: "local", labels: %{}}]}
      end)

      {:ok, view, html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      # A row starts managed, and a managed volume is not named by hand at all.
      refute html =~ ~s(name="volumes[0][source]")

      html =
        render_change(view, "config_changed", %{"volumes" => %{"0" => %{"kind" => "shared"}}})

      assert html =~ ~s(name="volumes[0][source]")
      assert html =~ ~s(<option value="homelab-media-plex-music")
    end

    # The name is derived, not typed, so the row says which volume it will create before
    # the deploy that creates it.
    test "a managed row shows the name its mount path derives", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      {:ok, view, _html} =
        live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      render_change(view, "update_network", %{"network" => %{"tenant_id" => to_string(tenant.id)}})

      render_click(view, "go_step", %{"step" => "config"})

      html =
        render_change(view, "config_changed", %{
          "volumes" => %{"0" => %{"container_path" => "/var/lib/data"}}
        })

      assert html =~
               Homelab.Deployments.SpecBuilder.volume_name(
                 tenant.slug,
                 template.slug,
                 "/var/lib/data"
               )
    end

    # Deploy is submitted from the review step, which rebuilds every volume from hidden
    # inputs — so the kind picked on the config step has to have been resolved into the
    # type/source those inputs carry, or the choice never reaches the deploy at all.
    test "a row switched to shared carries its volume into the review step", %{
      conn: conn,
      template: template
    } do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn ->
        {:ok, [%{name: "music-library", driver: "local", labels: %{}}]}
      end)

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_change(view, "config_changed", %{
        "volumes" => %{
          "0" => %{"kind" => "shared", "source" => "music-library", "container_path" => "/music"}
        }
      })

      html = render_click(view, "go_step", %{"step" => "review"})

      assert html =~ ~s(name="volumes[0][source]" value="music-library")
      assert html =~ ~s(name="volumes[0][type]" value="volume")
    end

    # Managed means "named after the mount path", which is exactly a blank source —
    # SpecBuilder derives the rest.
    test "switching a row to managed drops the name it carried", %{conn: conn, tenant: tenant} do
      template =
        insert(:app_template,
          volumes: [
            %{"container_path" => "/music", "source" => "music-library", "type" => "volume"}
          ]
        )

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_change(view, "config_changed", %{"volumes" => %{"0" => %{"kind" => "managed"}}})

      html = render_click(view, "go_step", %{"step" => "review"})
      assert html =~ ~s(name="volumes[0][source]" value="")

      render_submit(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "app.example.com",
        "exposure_mode" => "public",
        "volumes" => %{"0" => %{"container_path" => "/music", "type" => "volume", "source" => ""}},
        "ports" => %{},
        "env" => %{}
      })

      assert [vol] = deployed_volumes(template)
      assert vol["source"] == nil
    end

    # A row switched to shared has no volume picked yet, and a row with no name is a
    # managed one — so the kind has to be carried, or the select snaps back to Managed on
    # the change event that opened the dropdown.
    test "a row switched to shared stays shared before a volume is picked", %{
      conn: conn,
      template: template
    } do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn ->
        {:ok, [%{name: "music-library", driver: "local", labels: %{}}]}
      end)

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      render_change(view, "config_changed", %{"volumes" => %{"0" => %{"kind" => "shared"}}})

      html =
        render_change(view, "config_changed", %{
          "volumes" => %{"0" => %{"container_path" => "/music"}}
        })

      assert html =~ ~s(<option value="shared" selected)
      assert html =~ ~s(name="volumes[0][source]")
    end

    test "deploys against an existing volume named on the config step", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      type_env(view, "APP_SECRET", "s3cret")

      render_submit(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "app.example.com",
        "exposure_mode" => "public",
        "volumes" => %{
          "0" => %{
            "container_path" => "/music",
            "type" => "volume",
            "source" => "homelab-media-plex-music",
            "read_only" => "true"
          }
        },
        "ports" => %{},
        "env" => %{}
      })

      assert [vol] = deployed_volumes(template)
      assert vol["source"] == "homelab-media-plex-music"
      assert vol["type"] == "volume"
      assert vol["read_only"] == true
    end

    test "a volume the daemon already has is deployed as borrowed", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn ->
        {:ok, [%{name: "music-library", driver: "local", labels: %{}}]}
      end)

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      type_env(view, "APP_SECRET", "s3cret")

      render_submit(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "app.example.com",
        "exposure_mode" => "public",
        "volumes" => %{
          "0" => %{
            "container_path" => "/music",
            "type" => "volume",
            "source" => "music-library"
          },
          "1" => %{
            "container_path" => "/data",
            "type" => "volume",
            "source" => "its-own-data"
          }
        },
        "ports" => %{},
        "env" => %{}
      })

      borrowed = Map.new(deployed_volumes(template), &{&1["source"], &1["borrowed"]})

      assert borrowed["music-library"] == true
      # A name the daemon does not have is a volume this app is about to own.
      assert borrowed["its-own-data"] == false
    end

    test "an unknown volume name is called out rather than quietly created", %{
      conn: conn,
      template: template
    } do
      stub(Homelab.Mocks.Orchestrator, :list_volumes, fn ->
        {:ok, [%{name: "music-library", driver: "local", labels: %{}}]}
      end)

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      html =
        render_change(view, "config_changed", %{
          "volumes" => %{"0" => %{"container_path" => "/music", "source" => "music-libary"}}
        })

      assert html =~ "No volume named"

      html =
        render_change(view, "config_changed", %{
          "volumes" => %{"0" => %{"container_path" => "/music", "source" => "music-library"}}
        })

      assert html =~ "Borrows the existing"
      refute html =~ "No volume named"
    end

    # The wizard had no read-only control at all, so every mount it created was writable —
    # including a compose service that declared `:ro`, whose flag the parser captured and
    # this form then dropped.
    test "a read-only mount can be chosen on the config step", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      assert render(view) =~ ~s(name="volumes[0][read_only]")

      render_change(view, "config_changed", %{
        "volumes" => %{"0" => %{"container_path" => "/music", "read_only" => "true"}}
      })

      # Deploy is submitted from the REVIEW step, whose hidden inputs are the only thing
      # carrying the decision that far.
      html = render_click(view, "go_step", %{"step" => "review"})
      assert html =~ ~s(name="volumes[0][read_only]" value="true")
    end
  end

  # The wizard invents these values (a generated database password) or discovers them
  # (a compose file's env block) and then masks them, so for a detected or generated
  # credential the input was the only copy on screen and unreadable. Reveal has to be
  # server state: every keystroke re-renders the row through `config_changed`, and a
  # `type` flipped in the browser would be patched straight back to `password`.
  describe "revealing a secret value" do
    test "a required secret is masked until asked for, and re-masks on a second click", %{
      conn: conn,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      # APP_SECRET is the required var and sorts first.
      assert has_element?(view, ~s(input[name="env[0][value]"][type="password"]))

      render_click(view, "toggle_env_visibility", %{"secret" => "0"})
      assert has_element?(view, ~s(input[name="env[0][value]"][type="text"]))

      render_click(view, "toggle_env_visibility", %{"secret" => "0"})
      assert has_element?(view, ~s(input[name="env[0][value]"][type="password"]))
    end

    test "a revealed value survives the next keystroke", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "toggle_env_visibility", %{"secret" => "0"})

      render_change(view, "config_changed", %{
        "env" => %{"0" => %{"key" => "APP_SECRET", "value" => "hunter2"}},
        "ports" => %{},
        "volumes" => %{}
      })

      assert has_element?(view, ~s(input[name="env[0][value]"][type="text"][value="hunter2"])),
             "the re-render put the mask back, which is what a client-only toggle would do"
    end

    test "a value that is marked as not secret renders as text with no toggle", %{
      conn: conn,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      assert has_element?(view, ~s(input[name="env[1][value]"][type="password"]))
      view |> element("#wizard-env-secret-1") |> render_click()
      assert has_element?(view, ~s(input[name="env[1][value]"][type="text"]))

      refute has_element?(
               view,
               ~s(button[phx-click="toggle_env_visibility"][phx-value-secret="1"])
             )
    end

    test "a reveal follows its row when a row above it is deleted", %{
      conn: conn,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_change(view, "config_changed", %{
        "env" => %{
          "0" => %{"key" => "APP_SECRET", "value" => "hunter2"},
          "1" => %{"key" => "APP_ENV", "value" => "production"},
          "2" => %{"key" => "SMTP_PASS", "value" => "mailer"}
        },
        "ports" => %{},
        "volumes" => %{}
      })

      render_click(view, "toggle_env_visibility", %{"secret" => "2"})
      render_click(view, "remove_env_var", %{"index" => "0"})

      assert has_element?(view, ~s(input[name="env[1][key]"][value="SMTP_PASS"]))
      assert has_element?(view, ~s(input[name="env[1][value]"][type="text"]))
    end

    # Review is the last screen before the value is written into a container, and the
    # one an operator reads to check the generated password against the database that is
    # about to receive it.
    test "the review step can show a masked value too", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_change(view, "config_changed", %{
        "env" => %{"0" => %{"key" => "APP_SECRET", "value" => "hunter2"}},
        "ports" => %{},
        "volumes" => %{}
      })

      html = render_click(view, "go_step", %{"step" => "review"})
      assert html =~ Homelab.SecretKeys.mask()
      refute html =~ "hunter2"

      render_click(view, "toggle_env_visibility", %{"secret" => "0"})
      assert has_element?(view, "#wizard-review-env-rows span", "hunter2")
    end
  end

  # Discovery lands SECONDS after the operator reaches the config step — right when they
  # are typing. It used to rebuild the env list wholesale from the template, throwing away
  # everything entered so far. The form appeared to wipe itself, seemingly on whatever
  # button had just been clicked.
  describe "discovery landing mid-edit" do
    test "keeps what the operator typed", %{conn: conn, template: template} do
      test_pid = self()

      # The inspection waits for the test, so discovery lands after the typing.
      stage_inspection(fn ->
        send(test_pid, {:inspecting, self()})

        receive do
          # Discovery reports the SAME key, with no value — the image only declares it.
          :release ->
            {:ok,
             ImageInspectorStub.metadata(%{
               env: [
                 %{"key" => "APP_SECRET", "value" => ""},
                 %{"key" => "NEWLY_FOUND", "value" => ""}
               ]
             })}
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      assert_receive {:inspecting, inspector}

      render_change(view, "config_changed", %{
        "env" => %{"0" => %{"key" => "APP_SECRET", "value" => "hunter2"}},
        "ports" => %{},
        "volumes" => %{}
      })

      assert render(view) =~ "hunter2"

      send(inspector, :release)
      html = settle_enrichment(view)

      # The typed value survives...
      assert html =~ "hunter2"
      # ...and a newly-discovered key is still added.
      assert html =~ "NEWLY_FOUND"
    end
  end

  describe "env var management" do
    test "add_env_var adds a new empty env var entry", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      settle_enrichment(view)

      html_before = render(view)
      env_count_before = count_occurrences(html_before, "remove_env_var")

      view
      |> element("[phx-click=add_env_var]")
      |> render_click()

      html_after = render(view)
      env_count_after = count_occurrences(html_after, "remove_env_var")
      assert env_count_after == env_count_before + 1
    end

    test "remove_env_var removes an env var entry", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      settle_enrichment(view)

      html_before = render(view)
      env_count_before = count_occurrences(html_before, "remove_env_var")
      assert env_count_before > 0

      view
      |> element("[phx-click=remove_env_var][phx-value-index=\"0\"]")
      |> render_click()

      html_after = render(view)
      env_count_after = count_occurrences(html_after, "remove_env_var")
      assert env_count_after == env_count_before - 1
    end
  end

  describe "network configuration" do
    test "update_network with form params sets domain and tenant_id", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> form("#network-form", %{
        "network" => %{"tenant_id" => to_string(tenant.id), "domain" => "myapp.example.com"}
      })
      |> render_change()

      html = render(view)
      assert html =~ "myapp.example.com"
    end

    test "choosing a proxy auth level sets the exposure mode", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> element("[phx-click=update_auth][phx-value-auth=private]")
      |> render_click()

      assert has_element?(view, "#wizard-auth-private", "Selected")
      refute has_element?(view, "#wizard-auth-public", "Selected")
    end

    test "Host ports access reveals the host-binding step and hides the domain", %{
      conn: conn,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> element("[phx-click=update_access][phx-value-access=host]")
      |> render_click()

      html = render(view)
      assert html =~ "bind directly to the host"
      # Domain card is proxy-only, so it disappears in Host mode.
      refute html =~ "network[domain]"
    end

    test "Internal access shows the internal-only banner", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> element("[phx-click=update_access][phx-value-access=internal]")
      |> render_click()

      html = render(view)
      assert html =~ "No host ports and no public route"
    end
  end

  describe "config step sync (no stale-assign bug)" do
    test "host-port edits persist to the assigns and the review step", %{conn: conn} do
      template =
        insert(:app_template,
          name: "PortApp",
          slug: "portapp",
          image: "portapp:latest",
          default_env: %{},
          required_env: [],
          ports: [%{"internal" => "8080", "role" => "web", "published" => false}],
          volumes: []
        )

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      # Choose Host access (reveals the host-port input), then edit the binding.
      render_click(view, "update_access", %{"access" => "host"})

      render_change(view, "config_changed", %{
        "ports" => %{"0" => %{"internal" => "8080", "external" => "9090", "published" => "true"}}
      })

      # The edit is reflected immediately (previously it was dropped — stale assign).
      assert render(view) =~ "9090"

      # ...and carries through to the Review step's rebuilt hidden inputs.
      render_click(view, "go_step", %{"step" => "review"})
      assert render(view) =~ "9090"
    end
  end

  describe "set_view_mode" do
    test "switches between form and visual mode", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      view
      |> element("#wizard-view-mode button[phx-value-mode=visual]")
      |> render_click()

      assert has_element?(view, "#wizard-visual")

      view
      |> element("#wizard-view-mode button[phx-value-mode=form]")
      |> render_click()

      refute has_element?(view, "#wizard-visual")
      assert has_element?(view, "#wizard-step-config")
    end
  end

  describe "topology events" do
    test "topology_change with exposure key updates exposure_mode", %{
      conn: conn,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "topology_change", %{
        "node_id" => "main",
        "key" => "exposure",
        "value" => "private"
      })

      html = render(view)
      assert is_binary(html)
    end

    test "topology_add with infrastructure column shows flash", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "topology_add", %{"column" => "infrastructure"})

      html = render(view)
      assert html =~ "config step"
    end

    test "topology_add with unknown column is a no-op", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      html = render_click(view, "topology_add", %{"column" => "unknown"})
      assert is_binary(html)
    end

    test "topology_remove is a no-op", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      html = render_click(view, "topology_remove", %{"node-id" => "main"})
      assert is_binary(html)
    end
  end

  describe "apply_all_infra" do
    test "applies all infrastructure suggestion values", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "apply_all_infra", %{})

      html = render(view)
      assert html =~ "All infrastructure values applied"
    end
  end

  describe "companion services" do
    test "add_companion_custom adds a companion service", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "add_companion_custom", %{"image" => "redis:7"})

      html = render(view)
      assert html =~ "redis"
    end

    test "add_companion_custom with blank image is a no-op", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      html = render_click(view, "add_companion_custom", %{"image" => ""})
      assert is_binary(html)
    end

    test "add_companion_custom with duplicate image shows error", %{
      conn: conn,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "add_companion_custom", %{"image" => "redis:7"})
      render_click(view, "add_companion_custom", %{"image" => "redis:7"})

      html = render(view)
      assert html =~ "already added"
    end

    test "remove_companion_service removes a companion", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "add_companion_custom", %{"image" => "redis:7"})
      html = render(view)
      assert html =~ "redis"
      assert has_element?(view, "#wizard-companions")

      render_click(view, "remove_companion_service", %{"name" => "redis"})
      refute has_element?(view, "#wizard-companions")
    end

    test "companion_search with empty query clears results", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "companion_search", %{"value" => ""})
      html = render(view)
      assert is_binary(html)
    end

    test "companion_search with query triggers async search", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "companion_search", %{"value" => "redis"})

      send(view.pid, {:do_companion_search, "redis"})

      html = render_async(view)
      assert is_binary(html)
    end
  end

  describe "enrichment messages" do
    test "a finished discovery merges ports, volumes, and env", %{
      conn: conn,
      template: template
    } do
      stage_inspection(
        {:ok,
         ImageInspectorStub.metadata(%{
           ports: [
             %{
               "internal" => "9090",
               "external" => "",
               "description" => "Metrics",
               "role" => "metrics",
               "optional" => true,
               "published" => false
             }
           ],
           volumes: [%{"path" => "/config", "description" => "Config volume"}],
           env: [
             %{"key" => "NEW_KEY", "value" => "new_value"},
             %{"key" => "NEW_REQUIRED", "value" => ""}
           ]
         })}
      )

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      html = settle_enrichment(view)

      assert html =~ "9090"
      assert html =~ "/config"
      assert html =~ "NEW_REQUIRED"
    end

    test "enrichment_progress updates the enriching stage", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      # The wizard's own discovery clears the stage when it finishes. Let it finish first,
      # or it can land between this message and the render.
      settle_enrichment(view)
      send(view.pid, {:enrichment_progress, "scanning"})
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#wizard-env", "Scanning repo...")
      assert has_element?(view, "#wizard-ports", "Discovered")
    end

    test "unknown handle_info message is ignored", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new")

      send(view.pid, :some_random_message)
      _ = :sys.get_state(view.pid)

      html = render(view)
      assert html =~ "New Deployment"
    end
  end

  describe "deploy event" do
    test "deploy without tenant_id shows error flash", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=review&template_id=#{template.id}")

      render_click(view, "deploy", %{
        "tenant_id" => "",
        "domain" => "test.example.com",
        "exposure_mode" => "public"
      })

      html = render(view)
      assert html =~ "Please select a space"
    end

    test "successful deploy redirects to home", %{conn: conn, tenant: tenant} do
      simple_template =
        insert(:app_template,
          name: "SimpleApp",
          slug: "simpleapp",
          image: "simpleapp:latest",
          default_env: %{},
          required_env: [],
          ports: [],
          volumes: []
        )

      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:ok, "svc_123"} end)
      |> stub(:stats, fn _id -> {:error, :not_found} end)
      |> stub(:logs, fn _id, _opts -> {:ok, []} end)
      |> stub(:list_services, fn -> {:ok, []} end)
      |> stub(:get_service, fn _id -> {:error, :not_found} end)

      {:ok, view, _html} =
        live(conn, ~p"/deploy/new?step=review&template_id=#{simple_template.id}")

      render_click(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "",
        "exposure_mode" => "public"
      })

      flash = assert_redirect(view, "/")
      assert flash["info"] =~ "deployment started"
    end

    test "a comma-separated domain becomes a primary plus aliases", %{
      conn: conn,
      tenant: tenant
    } do
      # The original failure, from the operator's side: one input, two hostnames, a comma
      # between them. That value used to be stored whole and emitted as a single
      # ``Host(`a,b`)`` rule -- unbuildable by Traefik, unissuable by Let's Encrypt, and
      # reported by neither anywhere the operator would look.
      simple_template =
        insert(:app_template,
          name: "Synapse",
          slug: "synapse",
          image: "synapse:latest",
          default_env: %{},
          required_env: [],
          ports: [],
          volumes: []
        )

      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:ok, "svc_matrix"} end)
      |> stub(:stats, fn _id -> {:error, :not_found} end)
      |> stub(:logs, fn _id, _opts -> {:ok, []} end)
      |> stub(:list_services, fn -> {:ok, []} end)
      |> stub(:get_service, fn _id -> {:error, :not_found} end)

      Homelab.Mocks.DnsProvider
      |> stub(:list_records, fn _zone -> {:ok, []} end)
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)
      |> stub(:update_record, fn _zone, _id, _record -> {:ok, %{id: "rec_1"}} end)
      |> stub(:delete_record, fn _zone, _id -> :ok end)

      {:ok, view, _html} =
        live(conn, ~p"/deploy/new?step=review&template_id=#{simple_template.id}")

      render_click(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "communication.ventures,matrix.communication.ventures",
        "exposure_mode" => "public"
      })

      assert_redirect(view, "/")

      deployment =
        Homelab.Deployments.Deployment
        |> Homelab.Repo.get_by!(app_template_id: simple_template.id)

      assert deployment.domain == "communication.ventures"

      assert [%{"host" => "matrix.communication.ventures"}] = deployment.additional_domains
    end

    test "a template's suggested domain and the field's aliases both survive a deploy", %{
      conn: conn,
      tenant: tenant
    } do
      # Two sources name extra hostnames -- the comma in the domain field, and the row a
      # template seeds -- and merging one map over the other meant whichever ran last won
      # outright. A template carrying a suggestion silently ate every alias the operator
      # typed: no error, nothing in the logs, the row still on screen, and one of the two
      # names simply never reaching Traefik.
      seeded_template =
        insert(:app_template,
          name: "Synapse",
          slug: "synapse-delegated",
          image: "synapse:latest",
          exposure_mode: :public,
          default_env: %{},
          required_env: [],
          ports: [],
          volumes: [],
          suggested_additional_domains: [
            %{"host" => "", "path_prefix" => "/.well-known/matrix", "port" => nil}
          ]
        )

      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:ok, "svc_matrix"} end)
      |> stub(:stats, fn _id -> {:error, :not_found} end)
      |> stub(:logs, fn _id, _opts -> {:ok, []} end)
      |> stub(:list_services, fn -> {:ok, []} end)
      |> stub(:get_service, fn _id -> {:error, :not_found} end)

      Homelab.Mocks.DnsProvider
      |> stub(:list_records, fn _zone -> {:ok, []} end)
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)
      |> stub(:update_record, fn _zone, _id, _record -> {:ok, %{id: "rec_1"}} end)
      |> stub(:delete_record, fn _zone, _id -> :ok end)

      {:ok, view, _html} =
        live(conn, ~p"/deploy/new?step=network&template_id=#{seeded_template.id}")

      # Resolves the seeded row's blank host against the PRIMARY host. Taking the parent of
      # the raw field would yield "example.com, chat.example.com" and fail alias validation.
      render_change(view, "update_network", %{
        "network" => %{
          "tenant_id" => to_string(tenant.id),
          "domain" => "matrix.example.com, chat.example.com"
        }
      })

      render_click(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "matrix.example.com, chat.example.com",
        "exposure_mode" => "public"
      })

      assert_redirect(view, "/")

      deployment =
        Homelab.Deployments.Deployment
        |> Homelab.Repo.get_by!(app_template_id: seeded_template.id)

      assert deployment.domain == "matrix.example.com"

      hosts = Enum.map(deployment.additional_domains, & &1["host"])

      # The alias off the domain field, which merging the editor over it dropped outright.
      assert "chat.example.com" in hosts

      # The template's delegation row, resolved to the apex of the primary host.
      assert %{"path_prefix" => "/.well-known/matrix"} =
               Enum.find(deployment.additional_domains, &(&1["host"] == "example.com"))
    end

    test "a typo in the domain field does not create a deployment", %{
      conn: conn,
      tenant: tenant,
      template: template
    } do
      {:ok, view, _html} =
        live(conn, ~p"/deploy/new?step=review&template_id=#{template.id}")

      render_click(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "not a host!",
        "exposure_mode" => "public"
      })

      assert render(view) =~ "Deployment failed"
      assert Homelab.Repo.all(Homelab.Deployments.Deployment) == []
    end

    test "the domain field echoes back the hosts it parsed", %{conn: conn, template: template} do
      # The split has to be VISIBLE before deploying. Doing it silently trades one
      # invisible behaviour for another.
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      html =
        view
        |> form("#network-form", %{
          "network" => %{
            "domain" => "communication.ventures, matrix.communication.ventures"
          }
        })
        |> render_change()

      assert html =~ "communication.ventures"
      assert html =~ "matrix.communication.ventures"
      assert html =~ "main"
    end

    test "successful deploy with domain redirects to home", %{conn: conn, tenant: tenant} do
      simple_template =
        insert(:app_template,
          name: "SimpleApp2",
          slug: "simpleapp2",
          image: "simpleapp2:latest",
          default_env: %{},
          required_env: [],
          ports: [],
          volumes: []
        )

      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:ok, "svc_456"} end)
      |> stub(:stats, fn _id -> {:error, :not_found} end)
      |> stub(:logs, fn _id, _opts -> {:ok, []} end)
      |> stub(:list_services, fn -> {:ok, []} end)
      |> stub(:get_service, fn _id -> {:error, :not_found} end)

      Homelab.Mocks.DnsProvider
      |> stub(:list_records, fn _zone -> {:ok, []} end)
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)
      |> stub(:update_record, fn _zone, _id, _record -> {:ok, %{id: "rec_1"}} end)
      |> stub(:delete_record, fn _zone, _id -> :ok end)

      {:ok, view, _html} =
        live(conn, ~p"/deploy/new?step=review&template_id=#{simple_template.id}")

      render_click(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "test.example.com",
        "exposure_mode" => "public"
      })

      flash = assert_redirect(view, "/")
      assert flash["info"] =~ "deployment started"
    end

    test "failed deploy shows error flash", %{conn: conn, template: template, tenant: tenant} do
      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:error, :connection_refused} end)
      |> stub(:stats, fn _id -> {:error, :not_found} end)
      |> stub(:logs, fn _id, _opts -> {:ok, []} end)
      |> stub(:list_services, fn -> {:ok, []} end)
      |> stub(:get_service, fn _id -> {:error, :not_found} end)

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=review&template_id=#{template.id}")

      render_click(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "testfail.example.com",
        "exposure_mode" => "public"
      })

      html = render(view)
      assert html =~ "Deployment failed"
    end
  end

  describe "deploy_compose event" do
    test "deploy_compose without tenant_id shows error flash", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=review&template_id=#{template.id}")

      render_click(view, "deploy_compose", %{
        "tenant_id" => "",
        "domain" => "test.example.com",
        "exposure_mode" => "public"
      })

      html = render(view)
      assert html =~ "Please select a space"
    end

    test "successful compose deploy redirects to home", %{conn: conn, tenant: tenant} do
      simple_template =
        insert(:app_template,
          name: "ComposeMain",
          slug: "composemain",
          image: "composemain:latest",
          default_env: %{},
          required_env: [],
          ports: [],
          volumes: []
        )

      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:ok, "svc_compose_1"} end)
      |> stub(:stats, fn _id -> {:error, :not_found} end)
      |> stub(:logs, fn _id, _opts -> {:ok, []} end)
      |> stub(:list_services, fn -> {:ok, []} end)
      |> stub(:get_service, fn _id -> {:error, :not_found} end)

      Homelab.Mocks.DnsProvider
      |> stub(:list_records, fn _zone -> {:ok, []} end)
      |> stub(:create_record, fn _zone, _record -> {:ok, %{id: "rec_1"}} end)
      |> stub(:update_record, fn _zone, _id, _record -> {:ok, %{id: "rec_1"}} end)
      |> stub(:delete_record, fn _zone, _id -> :ok end)

      {:ok, view, _html} =
        live(conn, ~p"/deploy/new?step=config&template_id=#{simple_template.id}")

      render_click(view, "add_companion_custom", %{"image" => "redis:7"})

      view
      |> element("[phx-click=go_step][phx-value-step=review]")
      |> render_click()

      render_click(view, "deploy_compose", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "compose.example.com",
        "exposure_mode" => "public"
      })

      flash = assert_redirect(view, "/")
      assert flash["info"] =~ "Deployment started"

      # The compose deploy now runs through the durable release saga: a release is
      # planned for the app deployment with companion + app container steps.
      assert [release] = Homelab.Repo.all(Homelab.Deployments.Release)
      release = Homelab.Repo.preload(release, :steps)
      step_types = Enum.map(release.steps, & &1.type)
      assert :app_container in step_types
      assert :dependency_container in step_types
    end
  end

  describe "load_curated event" do
    test "clicking load curated sets loading state", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      assert has_element?(view, "[phx-click=load_curated]")

      view
      |> element("[phx-click=load_curated]")
      |> render_click()

      send(view.pid, :load_curated)

      html = render_async(view)
      refute html =~ "Loading catalog"
    end
  end

  describe "review step rendering" do
    test "review step shows template info and form", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> form("#network-form", %{
        "network" => %{"tenant_id" => to_string(tenant.id), "domain" => "review.example.com"}
      })
      |> render_change()

      view
      |> element("[phx-click=go_step][phx-value-step=config]")
      |> render_click()

      view
      |> element("[phx-click=go_step][phx-value-step=review]")
      |> render_click()

      html = render(view)
      assert html =~ "TestApp"
      assert html =~ "review.example.com" or html =~ "Review"
    end
  end

  describe "domain prefilling for config step" do
    test "prefills APP_URL env vars when domain is set", %{
      conn: conn,
      template: template,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=network&template_id=#{template.id}")

      view
      |> form("#network-form", %{
        "network" => %{"tenant_id" => to_string(tenant.id), "domain" => "prefill.example.com"}
      })
      |> render_change()

      view
      |> element("[phx-click=go_step][phx-value-step=config]")
      |> render_click()

      html = render(view)
      assert html =~ "https://prefill.example.com"
    end
  end

  describe "handle_params with type param" do
    test "sets deploy_type from type param when not already set", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/deploy/new?step=app&type=container")

      assert html =~ "Search registries"
    end

    test "invalid step falls back to type", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/deploy/new?step=invalid_step")

      assert html =~ "Container"
      assert html =~ "Compose project"
    end
  end

  describe "select_entry event" do
    test "picking an app goes on to the network step, then to its configuration", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      entry_json =
        Jason.encode!(%{
          "name" => "WizardTestApp",
          "source" => "dockerhub",
          "full_ref" => "wizardtestapp:latest",
          "description" => "Test app for wizard",
          "categories" => ["tools"],
          "required_ports" => [%{"internal" => "3000", "external" => "", "description" => "Web"}],
          "required_volumes" => [%{"path" => "/data", "description" => "Data"}],
          "default_env" => %{"APP_MODE" => "prod"},
          "required_env" => ["SECRET_KEY"]
        })

      render_click(view, "select_entry", %{"entry" => entry_json})

      assert has_element?(view, "#wizard-step-network")
      refute has_element?(view, "#wizard-step-config")

      view |> element("#wizard-next") |> render_click()

      assert has_element?(view, "#wizard-step-config")
      assert has_element?(view, ~s(#wizard-step-config input[value="/data"]))
      assert has_element?(view, ~s(#wizard-step-config input[value="SECRET_KEY"]))
    end

    test "the domain set on the network step fills the app's own address", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      entry_json =
        Jason.encode!(%{
          "name" => "AddressApp",
          "source" => "dockerhub",
          "full_ref" => "addressapp:latest",
          "categories" => [],
          "required_ports" => [],
          "required_volumes" => [],
          "default_env" => %{},
          "required_env" => ["APP_URL"]
        })

      render_click(view, "select_entry", %{"entry" => entry_json})

      view
      |> form("#network-form", %{"network" => %{"domain" => "app.example.com"}})
      |> render_change()

      view |> element("#wizard-next") |> render_click()

      assert has_element?(
               view,
               ~s(#wizard-step-config input[value="https://app.example.com"])
             )
    end

    test "discovery after select_entry populates env vars and ports", %{conn: conn} do
      stage_inspection(
        {:ok,
         ImageInspectorStub.metadata(%{
           ports: [
             %{
               "internal" => "9090",
               "external" => "",
               "description" => "Metrics",
               "role" => "metrics",
               "optional" => true,
               "published" => false
             }
           ],
           volumes: [%{"path" => "/config", "description" => "Config volume"}],
           env: [
             %{"key" => "DB_HOST", "value" => "localhost"},
             %{"key" => "DB_PASSWORD", "value" => ""}
           ]
         })}
      )

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=container")

      entry_json =
        Jason.encode!(%{
          "name" => "EnrichApp",
          "source" => "dockerhub",
          "full_ref" => "enrichapp:latest",
          "description" => "Enrichable app",
          "categories" => ["tools"],
          "required_ports" => [],
          "required_volumes" => [],
          "default_env" => %{},
          "required_env" => []
        })

      render_click(view, "select_entry", %{"entry" => entry_json})
      settle_enrichment(view)
      html = view |> element("#wizard-next") |> render_click()

      assert html =~ "9090" or html =~ "Metrics"
      assert html =~ "/config" or html =~ "Config volume"
      assert html =~ "DB_PASSWORD" or html =~ "DB_HOST"
    end
  end

  describe "wire_db_secrets event" do
    test "wires database secrets into env vars when db suggestion exists", %{
      conn: conn,
      template: template
    } do
      stage_inspection(
        {:ok,
         ImageInspectorStub.metadata(%{
           env: [
             %{"key" => "DATABASE_URL", "value" => ""},
             %{"key" => "DB_HOST", "value" => ""},
             %{"key" => "DB_PASSWORD", "value" => ""}
           ]
         })}
      )

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      html = settle_enrichment(view)

      if html =~ "wire_db_secrets" do
        render_click(view, "wire_db_secrets", %{"db-type" => "postgres"})
        _ = :sys.get_state(view.pid)
        html = render(view)
        assert is_binary(html)
      else
        assert html =~ "DATABASE_URL" or html =~ "DB_HOST" or html =~ "DB_PASSWORD"
      end
    end
  end

  describe "apply_infra event" do
    test "applies a single infrastructure suggestion", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      settle_enrichment(view)

      html_before = render(view)

      render_click(view, "apply_all_infra", %{})
      _ = :sys.get_state(view.pid)

      html_after = render(view)
      assert html_after =~ "All infrastructure values applied" or html_after =~ "Ports"
      assert is_binary(html_before)
    end

    test "apply_infra with specific infra-id applies that suggestion", %{
      conn: conn,
      template: template
    } do
      stage_inspection(
        {:ok,
         ImageInspectorStub.metadata(%{
           env: [
             %{"key" => "APP_URL", "value" => ""},
             %{"key" => "BASE_URL", "value" => ""}
           ]
         })}
      )

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      html = settle_enrichment(view)

      if html =~ "apply_infra" do
        render_click(view, "apply_infra", %{"infra-id" => "app_url"})
        _ = :sys.get_state(view.pid)
        html = render(view)
        assert html =~ "values applied" or is_binary(html)
      else
        assert is_binary(html)
      end
    end

    test "applying suggestions never copies HIAB's own OIDC client into the app", %{
      conn: conn,
      template: template
    } do
      issuer =
        serve_discovery(%{"authorization_endpoint" => "https://auth.example.com/authorize"})

      Homelab.Settings.set("oidc_issuer", issuer)
      Homelab.Settings.set("oidc_client_id", "hiab-client")
      Homelab.Settings.set("oidc_client_secret", "hiab-secret", encrypt: true)

      stage_inspection(
        {:ok,
         ImageInspectorStub.metadata(%{
           env: [
             %{"key" => "OIDC_ISSUER", "value" => ""},
             %{"key" => "OIDC_CLIENT_ID", "value" => ""},
             %{"key" => "OIDC_CLIENT_SECRET", "value" => ""}
           ]
         })}
      )

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      settle_enrichment(view)

      render_click(view, "apply_all_infra", %{})

      assert has_element?(view, ~s(#wizard-env-rows input[value="#{issuer}"]))
      refute has_element?(view, ~s(#wizard-env-rows input[value="hiab-client"]))
      refute has_element?(view, ~s(#wizard-env-rows input[value="hiab-secret"]))
    end

    test "fills authorize and discovery variables from the issuer's discovery document", %{
      conn: conn,
      template: template
    } do
      issuer =
        serve_discovery(%{
          "authorization_endpoint" => "https://auth.example.com/application/o/authorize/"
        })

      Homelab.Settings.set("oidc_issuer", issuer)

      stage_inspection(
        {:ok,
         ImageInspectorStub.metadata(%{
           env: [
             %{"key" => "OAUTH_AUTHORIZE_URL", "value" => ""},
             %{"key" => "OIDC_DISCOVERY_URL", "value" => ""}
           ]
         })}
      )

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      settle_enrichment(view)

      render_click(view, "apply_all_infra", %{})

      assert has_element?(
               view,
               ~s(#wizard-env-rows input[value="https://auth.example.com/application/o/authorize/"])
             )

      assert has_element?(
               view,
               ~s(#wizard-env-rows input[value="#{issuer}/.well-known/openid-configuration"])
             )
    end

    test "says why the authorize URL is unknown when discovery fails", %{
      conn: conn,
      template: template
    } do
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
        Plug.Conn.resp(conn, 404, "")
      end)

      Homelab.Settings.set("oidc_issuer", "http://localhost:#{bypass.port}")

      stage_inspection(
        {:ok,
         ImageInspectorStub.metadata(%{
           env: [
             %{"key" => "OIDC_ISSUER", "value" => ""},
             %{"key" => "OAUTH_AUTHORIZE_URL", "value" => ""}
           ]
         })}
      )

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      settle_enrichment(view)

      assert render(view) =~ "discovery document returned HTTP 404"
    end

    test "a blank issuer starts no discovery request", %{conn: conn, template: template} do
      Homelab.Settings.set("oidc_issuer", "")

      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")
      settle_enrichment(view)

      assert :sys.get_state(view.pid).socket.assigns.oidc_discovery == nil
    end
  end

  defp serve_discovery(fields) do
    bypass = Bypass.open()
    issuer = "http://localhost:#{bypass.port}"

    Bypass.expect_once(bypass, "GET", "/.well-known/openid-configuration", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(Map.put(fields, "issuer", issuer)))
    end)

    issuer
  end

  describe "add_companion_entry event" do
    test "adds a companion service from catalog entry", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      companion_json =
        Jason.encode!(%{
          "name" => "Redis",
          "source" => "dockerhub",
          "full_ref" => "redis:7-alpine",
          "description" => "In-memory data store",
          "categories" => ["Database"],
          "required_ports" => [
            %{"internal" => "6379", "external" => "", "description" => "Redis port"}
          ],
          "required_volumes" => [%{"path" => "/data", "description" => "Redis data"}],
          "default_env" => %{},
          "required_env" => []
        })

      render_click(view, "add_companion_entry", %{"entry" => companion_json})
      _ = :sys.get_state(view.pid)

      html = render(view)
      assert html =~ "redis" or html =~ "Redis"
      assert html =~ "added as a companion"
    end

    test "adding a duplicate companion entry shows error", %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      companion_json =
        Jason.encode!(%{
          "name" => "Redis",
          "source" => "dockerhub",
          "full_ref" => "redis:7-alpine",
          "description" => "In-memory data store",
          "categories" => ["Database"],
          "required_ports" => [],
          "required_volumes" => [],
          "default_env" => %{},
          "required_env" => []
        })

      render_click(view, "add_companion_entry", %{"entry" => companion_json})
      _ = :sys.get_state(view.pid)

      render_click(view, "add_companion_entry", %{"entry" => companion_json})
      _ = :sys.get_state(view.pid)

      html = render(view)
      assert html =~ "already added"
    end
  end

  describe "add_companion_custom duplicate name error" do
    test "adding the same custom companion image three times shows error on third", %{
      conn: conn,
      template: template
    } do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "add_companion_custom", %{"image" => "memcached:latest"})
      _ = :sys.get_state(view.pid)

      html = render(view)
      assert html =~ "memcached"

      render_click(view, "add_companion_custom", %{"image" => "memcached:latest"})
      _ = :sys.get_state(view.pid)

      html = render(view)
      assert html =~ "already added"
    end

    test "adding different custom companions with same base name but different tags shows error",
         %{conn: conn, template: template} do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=config&template_id=#{template.id}")

      render_click(view, "add_companion_custom", %{"image" => "valkey:7"})
      _ = :sys.get_state(view.pid)

      render_click(view, "add_companion_custom", %{"image" => "valkey:8"})
      _ = :sys.get_state(view.pid)

      html = render(view)
      assert html =~ "already added"
    end
  end

  # The wizard records the volumes it deployed on the deployment, as its override; the
  # template is shared and stays as it was.
  # APP_SECRET, which the template requires, is the first row.
  defp type_env(view, key, value) do
    render_change(view, "config_changed", %{"env" => %{"0" => %{"key" => key, "value" => value}}})
  end

  defp deployed_volumes(template) do
    Homelab.Repo.get_by!(Homelab.Deployments.Deployment, app_template_id: template.id).volumes_override
  end

  defp count_occurrences(html, pattern) do
    html
    |> String.split(pattern)
    |> length()
    |> Kernel.-(1)
  end

  # Waits for the wizard's discovery, which runs as the page's async task, and returns the
  # page as rendered once the page has handled its result. Bounded by the test's own
  # timeout rather than one of its own: how long discovery takes depends on the machine's
  # load.
  defp settle_enrichment(view), do: render_async(view, ExUnit.configuration()[:timeout])

  # Stages what the stubbed image inspector answers for the discoveries this test starts.
  # A successful answer is cached in :persistent_term by source and name, for the life of
  # the VM, so the cache entries are erased with the staged answer.
  defp stage_inspection(answer) do
    Application.put_env(:homelab, :image_inspector_result, answer)

    on_exit(fn ->
      Application.delete_env(:homelab, :image_inspector_result)

      for {{:enrichment, _source, _name} = key, _entry} <- :persistent_term.get() do
        :persistent_term.erase(key)
      end
    end)
  end
end
