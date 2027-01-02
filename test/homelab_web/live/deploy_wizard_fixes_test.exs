defmodule HomelabWeb.DeployWizardFixesTest do
  @moduledoc """
  The view switch, the topology's exposure dropdown, the access the wizard opens on, and
  where a deploy records what was chosen.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory
  import Mox

  alias Homelab.Catalogs.Curated
  alias Homelab.Deployments.{Access, Deployment, SpecBuilder}
  alias Homelab.Repo
  alias HomelabWeb.Topology

  @moduletag :capture_log

  setup :set_mox_global

  setup do
    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)
    stub(Homelab.Mocks.Orchestrator, :list_volumes, fn -> {:ok, []} end)
    :ok
  end

  defp gitea(attrs \\ []) do
    insert(
      :app_template,
      Keyword.merge(
        [
          name: "Gitea",
          slug: "gitea",
          image: "gitea/gitea:1.22",
          exposure_mode: :sso_protected,
          ports: [%{"internal" => "3000", "role" => "web"}],
          volumes: [%{"container_path" => "/data"}]
        ],
        attrs
      )
    )
  end

  defp open(conn, template, step),
    do: live(conn, ~p"/deploy/new?step=#{step}&template_id=#{template.id}")

  describe "the Form / Visual switch" do
    test "clicking the selected option keeps it selected", %{conn: conn} do
      {:ok, view, _html} = open(conn, gitea(), "config")

      view |> element("#wizard-view-mode button", "Form") |> render_click()

      assert has_element?(view, "#wizard-view-mode [aria-selected=true]", "Form")
      assert has_element?(view, "#wizard-step-config")
      refute has_element?(view, "#wizard-visual")

      view |> element("#wizard-view-mode button", "Visual") |> render_click()
      view |> element("#wizard-view-mode button", "Visual") |> render_click()

      assert has_element?(view, "#wizard-view-mode [aria-selected=true]", "Visual")
      assert has_element?(view, "#wizard-visual")
    end
  end

  describe "the topology's exposure dropdown" do
    test "the exposure property's value is one of its options' values" do
      %{nodes: nodes} =
        Topology.from_wizard_state(%{
          selected_template: build(:app_template),
          domain: "git.example.com",
          exposure_mode: "sso_protected"
        })

      exposure =
        nodes
        |> Enum.find(&(&1.id == "gateway"))
        |> Map.fetch!(:properties)
        |> Enum.find(&(&1.key == "exposure"))

      assert exposure.value == "sso_protected"
      assert exposure.value in Enum.map(exposure.options, fn {_label, value} -> value end)
      assert exposure.display == "SSO Protected"
    end

    test "the visual editor's dropdown marks the current exposure", %{conn: conn} do
      {:ok, view, _html} = open(conn, gitea(), "network")
      render_change(view, "update_network", %{"network" => %{"domain" => "git.example.com"}})
      view |> element("#wizard-view-mode button", "Visual") |> render_click()

      select = "#select-gateway-exposure"
      assert has_element?(view, "#{select} .search-select-value", "SSO Protected")
      assert has_element?(view, "#{select} [role=option][aria-selected=true]", "SSO Protected")
      assert view |> render() |> LazyHTML.from_fragment() |> selected_count(select) == 1
    end

    test "the review step's read-only topology names the exposure", %{conn: conn} do
      {:ok, view, _html} = open(conn, gitea(), "network")
      render_change(view, "update_network", %{"network" => %{"domain" => "git.example.com"}})
      render_click(view, "go_step", %{"step" => "review"})

      assert has_element?(view, "#wizard-topology", "SSO Protected")
    end
  end

  defp selected_count(document, select) do
    document
    |> LazyHTML.query("#{select} [role=option][aria-selected=true]")
    |> Enum.count()
  end

  describe "the access the wizard opens on" do
    for {mode, access} <- [
          {:sso_protected, "proxy"},
          {:public, "proxy"},
          {:private, "proxy"}
        ] do
      test "a #{mode} template opens on #{mode}", %{conn: conn} do
        {:ok, view, _html} = open(conn, gitea(exposure_mode: unquote(mode)), "network")

        assert has_element?(view, "#wizard-access-#{unquote(access)}", "Selected")
        assert has_element?(view, "#wizard-auth-#{unquote(mode)}", "Selected")

        for other <- ~w(public sso_protected private) -- [to_string(unquote(mode))] do
          refute has_element?(view, "#wizard-auth-#{other}", "Selected")
        end
      end
    end

    test "an internal-only template opens on Internal only", %{conn: conn} do
      {:ok, view, _html} = open(conn, gitea(exposure_mode: :service), "network")

      assert has_element?(view, "#wizard-access-internal", "Selected")
      refute has_element?(view, "#wizard-auth")
    end
  end

  describe "deploying" do
    setup do
      Homelab.Mocks.Orchestrator
      |> stub(:deploy, fn _spec -> {:ok, "svc_1"} end)
      |> stub(:get_service, fn _id -> {:error, :not_found} end)
      |> stub(:list_services, fn -> {:ok, []} end)

      %{tenant: insert(:tenant)}
    end

    test "records the choices on the deployment and leaves the shared template alone", %{
      conn: conn,
      tenant: tenant
    } do
      template = gitea()
      {:ok, view, _html} = open(conn, template, "network")

      # Authentication "None".
      render_click(view, "update_auth", %{"auth" => "public"})

      render_submit(view, "deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "git.example.com",
        "ports" => %{"0" => %{"internal" => "3000", "role" => "web", "published" => "false"}},
        "volumes" => %{"0" => %{"container_path" => "/srv/git"}},
        "env" => %{}
      })

      reloaded = Repo.reload!(template)
      assert reloaded.exposure_mode == :sso_protected
      assert reloaded.ports == template.ports
      assert reloaded.volumes == template.volumes

      deployment = Repo.get_by!(Deployment, app_template_id: template.id)
      assert deployment.exposure_mode_override == "public"
      assert [%{"internal" => "3000"}] = deployment.ports_override
      assert [%{"container_path" => "/srv/git"}] = deployment.volumes_override
    end

    test "a compose import with a chosen app leaves that app's template alone", %{
      conn: conn,
      tenant: tenant
    } do
      template = gitea()
      {:ok, view, _html} = open(conn, template, "network")
      render_click(view, "update_auth", %{"auth" => "public"})

      render_click(view, "add_companion_custom", %{"image" => "redis:7"})

      render_submit(view, "deploy_compose", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "git.example.com",
        "ports" => %{"0" => %{"internal" => "3000", "role" => "web", "published" => "false"}},
        "volumes" => %{"0" => %{"container_path" => "/srv/git"}},
        "env" => %{}
      })

      reloaded = Repo.reload!(template)
      assert reloaded.exposure_mode == :sso_protected
      assert reloaded.ports == template.ports
      assert reloaded.volumes == template.volumes

      deployment = Repo.get_by!(Deployment, app_template_id: template.id)
      assert deployment.exposure_mode_override == "public"
      assert [%{"internal" => "3000"}] = deployment.ports_override
      assert [%{"container_path" => "/srv/git"}] = deployment.volumes_override
    end

    # With the app on the host's network, a database that took the app's access would
    # listen on the host's ports.
    for {what, event, params, image} <- [
          {"a suggested database", "add_companion_db", %{"db-type" => "postgres"},
           "postgres:16-alpine"},
          {"a cache added by its image", "add_companion_custom", %{"image" => "redis:7"},
           "redis:7"},
          {"a storage service from the search", "add_companion_entry",
           %{"entry" => ~s({"name": "MinIO", "full_ref": "minio/minio:latest"})},
           "minio/minio:latest"}
        ],
        access <- ["host", "host_network", "proxy"] do
      test "#{what} stays internal beside an app reached by #{access}", ctx do
        template = gitea(default_env: %{"POSTGRES_HOST" => "", "POSTGRES_PASSWORD" => ""})
        {:ok, view, _html} = open(ctx.conn, template, "network")
        render_click(view, "update_access", %{"access" => unquote(access)})
        render_click(view, unquote(event), unquote(Macro.escape(params)))

        render_submit(view, "deploy_compose", %{
          "tenant_id" => to_string(ctx.tenant.id),
          "domain" => "",
          "ports" => %{},
          "volumes" => %{},
          "env" => %{}
        })

        assert [added] =
                 Deployment
                 |> Repo.all()
                 |> Repo.preload(:app_template)
                 |> Enum.filter(&(&1.app_template.image == unquote(image)))

        assert Access.effective_exposure(added) == :service
        assert SpecBuilder.host_bindings(added) == []
        assert added.domain == nil
        assert added.tcp_routes == []
      end
    end

    test "an app added beside another keeps taking its access", ctx do
      {:ok, view, _html} = open(ctx.conn, gitea(), "network")
      render_click(view, "update_access", %{"access" => "host_network"})
      render_click(view, "add_companion_custom", %{"image" => "act-runner:1"})

      render_submit(view, "deploy_compose", %{
        "tenant_id" => to_string(ctx.tenant.id),
        "ports" => %{},
        "volumes" => %{},
        "env" => %{}
      })

      template = Repo.get_by!(Homelab.Catalog.AppTemplate, image: "act-runner:1")
      assert template.exposure_mode == :host_network
    end
  end

  # A database, cache or storage service of the catalog, deployed with every field left as
  # the wizard and the Catalog page show it.
  describe "infrastructure from the catalog" do
    for name <- ~w(PostgreSQL MariaDB MySQL MongoDB Redis Valkey RustFS InfluxDB) do
      test "#{name} opens with no domain, no TCP route and no host port", %{conn: conn} do
        {:ok, entries} = Curated.browse()
        entry = Enum.find(entries, &(&1.name == unquote(name)))
        refute Enum.any?(entry.required_ports, &(&1["published"] == true))

        template =
          gitea(slug: "db", name: entry.name, image: entry.full_ref, ports: entry.required_ports)
          |> Ecto.Changeset.change(exposure_mode: %Homelab.Catalog.AppTemplate{}.exposure_mode)
          |> Repo.update!()

        {:ok, view, _html} = open(conn, template, "network")

        assert has_element?(view, "input[name='network[domain]'][value='']")
        refute has_element?(view, "#wizard-access-host", "Selected")
        refute has_element?(view, "#wizard-access-host_network", "Selected")

        render_click(view, "go_step", %{"step" => "config"})
        assert has_element?(view, "input[name^='ports['][name$='[published]']")
        refute has_element?(view, "input[name^='ports['][name$='[published]'][checked]")
      end
    end
  end
end
