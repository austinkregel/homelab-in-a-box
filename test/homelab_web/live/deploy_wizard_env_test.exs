defmodule HomelabWeb.DeployWizardEnvTest do
  @moduledoc """
  What the wizard stores of the variables on its screen: every value on the deployment,
  encrypted, with the mark its switch shows, and none on the template.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments.{Deployment, Environment}
  alias Homelab.Repo

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  @pem "-----BEGIN KEY-----\nfirst\nsecond\n-----END KEY-----"

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:deploy, fn _spec -> {:ok, "svc_1"} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:get_service, fn _id -> {:error, :not_found} end)

    stub(Homelab.Mocks.DnsProvider, :list_records, fn _zone -> {:ok, []} end)

    %{tenant: insert(:tenant)}
  end

  defp deployment(slug) do
    template = Repo.get_by!(AppTemplate, slug: slug)
    Repo.get_by!(Deployment, app_template_id: template.id)
  end

  defp secret_keys(deployment), do: deployment |> Environment.secret_keys() |> Enum.sort()

  # The row of a variable, as its inputs are numbered.
  defp index(view, key) do
    [name] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(#wizard-env-rows input[value="#{key}"]))
      |> LazyHTML.attribute("name")

    [_, index] = Regex.run(~r/^env\[(\d+)\]\[key\]$/, name)
    index
  end

  defp type(view, key, value) do
    render_change(view, "config_changed", %{
      "env" => %{index(view, key) => %{"key" => key, "value" => value}}
    })
  end

  defp flip(view, key),
    do: view |> element("#wizard-env-secret-#{index(view, key)}") |> render_click()

  describe "an app from the catalog" do
    setup do
      template =
        insert(:app_template,
          slug: "notes",
          default_env: %{"TZ" => "UTC", "GREETING" => "hi"},
          required_env: ["ADMIN_TOKEN"],
          env_schema: %{"GREETING" => %{"secret" => false}},
          volumes: [],
          ports: []
        )

      %{template: template}
    end

    defp deploy(view, tenant) do
      render_click(view, "go_step", %{"step" => "review"})

      view
      |> render_submit("deploy", %{
        "tenant_id" => to_string(tenant.id),
        "domain" => "",
        "exposure_mode" => "service"
      })
    end

    test "every variable starts out secret, but one its template says is not", ctx do
      {:ok, view, _html} =
        live(ctx.conn, ~p"/deploy/new?step=config&template_id=#{ctx.template.id}")

      for key <- ~w(ADMIN_TOKEN TZ),
          do:
            assert(
              has_element?(view, "#wizard-env-secret-#{index(view, key)}[aria-checked=true]")
            )

      assert has_element?(
               view,
               "#wizard-env-secret-#{index(view, "GREETING")}[aria-checked=false]"
             )

      view |> element("button[phx-click=add_env_var]") |> render_click()
      assert has_element?(view, "#wizard-env-secret-3[aria-checked=true]")
    end

    test "each value is stored with the mark its switch shows", ctx do
      {:ok, view, _html} =
        live(ctx.conn, ~p"/deploy/new?step=config&template_id=#{ctx.template.id}")

      type(view, "ADMIN_TOKEN", "t0ken")
      flip(view, "TZ")
      deploy(view, ctx.tenant)

      deployment = deployment("notes")
      assert env_of(deployment) == %{"ADMIN_TOKEN" => "t0ken", "TZ" => "UTC", "GREETING" => "hi"}
      assert secret_keys(deployment) == ["ADMIN_TOKEN"]
      assert Repo.reload!(ctx.template).default_env == ctx.template.default_env
    end

    test "a value typed on the config step is not in the review step's page", ctx do
      {:ok, view, _html} =
        live(ctx.conn, ~p"/deploy/new?step=config&template_id=#{ctx.template.id}")

      type(view, "ADMIN_TOKEN", "t0ken")
      html = render_click(view, "go_step", %{"step" => "review"})
      refute html =~ "t0ken"
    end
  end

  describe "a compose file" do
    @compose """
    services:
      web:
        image: web:1
        environment:
          TZ: UTC
          DB_PASSWORD: web-pass
      db:
        image: postgres:17
        environment:
          TZ: UTC
          DB_PASSWORD: db-pass
          POSTGRES_PASSWORD: shared-pass
    """

    defp import_file(conn, yaml) do
      {:ok, view, _html} = live(conn, ~p"/deploy/new?step=app&type=compose")

      view
      |> form("form[phx-submit=parse_compose]", %{"compose_yaml" => yaml})
      |> render_submit()

      view
    end

    defp deploy_compose(view, tenant) do
      render_click(view, "deploy_compose", %{
        "tenant_id" => to_string(tenant.id),
        "exposure_mode" => "service",
        "domain" => ""
      })
    end

    test "its values are on the deployments, and the templates have the names", ctx do
      ctx.conn |> import_file(@compose) |> deploy_compose(ctx.tenant)

      assert env_of(deployment("web")) == %{"TZ" => "UTC", "DB_PASSWORD" => "web-pass"}

      assert env_of(deployment("db")) == %{
               "TZ" => "UTC",
               "DB_PASSWORD" => "db-pass",
               "POSTGRES_PASSWORD" => "shared-pass"
             }

      assert secret_keys(deployment("web")) == ["DB_PASSWORD", "TZ"]

      for %{source: "compose"} = template <- Repo.all(AppTemplate) do
        assert template.default_env == %{}
        assert "DB_PASSWORD" in template.required_env
      end

      refute inspect(Repo.all(AppTemplate), limit: :infinity) =~ "pass\""
    end

    # The screen lists a variable once, with the value of the first service that has it, by
    # name: DB_PASSWORD is that of db.
    test "an edit reaches the services with the value on the screen, and no other", ctx do
      view = import_file(ctx.conn, @compose)
      type(view, "TZ", "Europe/Berlin")
      type(view, "DB_PASSWORD", "typed-pass")
      flip(view, "TZ")
      deploy_compose(view, ctx.tenant)

      assert env_of(deployment("web")) == %{
               "TZ" => "Europe/Berlin",
               "DB_PASSWORD" => "web-pass"
             }

      assert %{"TZ" => "Europe/Berlin", "DB_PASSWORD" => "typed-pass"} = env_of(deployment("db"))
      refute "TZ" in secret_keys(deployment("web"))
      refute "TZ" in secret_keys(deployment("db"))
    end

    # A one-line input drops the line ends of the value it is given, and sends that with
    # every change to the form.
    test "a key with several lines keeps them when something else is typed", ctx do
      yaml = """
      services:
        web:
          image: web:1
          environment:
            TLS_KEY: "#{String.replace(@pem, "\n", "\\n")}"
            TZ: UTC
      """

      view = import_file(ctx.conn, yaml)
      type(view, "TLS_KEY", String.replace(@pem, "\n", ""))
      type(view, "TZ", "Etc/UTC")
      deploy_compose(view, ctx.tenant)

      assert env_of(deployment("web")) == %{"TLS_KEY" => @pem, "TZ" => "Etc/UTC"}
    end

    # The template of an earlier import can ask for a variable this file does not have.
    test "a service gets its own template when the one there asks for more", ctx do
      insert(:app_template, slug: "web", image: "web:1", required_env: ["OTHER"])
      ctx.conn |> import_file(@compose) |> deploy_compose(ctx.tenant)

      assert %{slug: "web-" <> _} =
               template = Repo.get_by!(AppTemplate, source: "compose", name: "web")

      assert template.required_env |> Enum.sort() == ["DB_PASSWORD", "TZ"]
      assert Repo.get_by!(Deployment, app_template_id: template.id).status != :failed
    end
  end
end
