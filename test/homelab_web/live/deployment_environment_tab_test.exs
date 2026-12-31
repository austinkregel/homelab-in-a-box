defmodule HomelabWeb.DeploymentEnvironmentTabTest do
  @moduledoc """
  Secrets on the Environment tab: a saved one is only on the page once an administrator
  asked for it, saving leaves alone what was not changed, and one that HIAB set can only be
  changed after a warning.
  """
  use HomelabWeb.ConnCase, async: false

  import Homelab.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Homelab.Deployments.{Environment, EnvVar, Release}
  alias Homelab.Repo

  setup :set_mox_global
  setup :verify_on_exit!

  @pem "-----BEGIN KEY-----\nfirst line\nsecond line\n-----END KEY-----\n"

  setup do
    Homelab.Mocks.Orchestrator
    |> stub(:list_services, fn -> {:ok, []} end)
    |> stub(:driver_id, fn -> "docker" end)
    |> stub(:display_name, fn -> "Docker" end)
    |> stub(:stats, fn _id -> {:error, :not_found} end)
    |> stub(:logs, fn _id, _opts -> {:ok, []} end)
    |> stub(:list_volumes, fn -> {:ok, []} end)
    |> stub(:undeploy, fn _id -> :ok end)
    |> stub(:deploy, fn _spec -> {:ok, "recreated_container"} end)

    Homelab.Mocks.Gateway
    |> stub(:driver_id, fn -> "traefik" end)
    |> stub(:display_name, fn -> "Traefik" end)

    # In the order of the table: 0 API_KEY, 1 DB_PASSWORD, 2 MODE, 3 SMTP_PASS, 4 TZ.
    template =
      insert(:app_template,
        name: "Notes",
        default_env: %{"SMTP_PASS" => "catalog-secret", "TZ" => "UTC", "MODE" => "default"}
      )

    tenant = insert(:tenant)

    deployment =
      insert(:deployment,
        tenant: tenant,
        app_template: template,
        status: :running,
        external_id: "c1",
        env_vars:
          env_vars(%{"API_KEY" => "operator-secret", "MODE" => "production"}) ++
            env_vars(%{"DB_PASSWORD" => "platform-secret"}, origin: :platform)
      )

    {:ok, tenant: tenant, deployment: deployment}
  end

  defp open(conn, deployment) do
    {:ok, view, _html} = live(conn, ~p"/deployments/#{deployment.id}?tab=environment")
    view
  end

  defp edit(conn, deployment) do
    view = open(conn, deployment)
    view |> element("#env-edit") |> render_click()
    view
  end

  defp click(view, selector), do: view |> element(selector) |> render_click()

  defp type(view, id, value) do
    view |> form("#env-form", %{"env" => %{id => %{"value" => value}}}) |> render_change()
  end

  defp save(view), do: view |> form("#env-form") |> render_submit()

  defp var(deployment, key), do: Repo.get_by!(EnvVar, deployment_id: deployment.id, key: key)

  defp releases, do: Repo.aggregate(Release, :count)

  describe "reading" do
    test "no secret is in the page until Show, whoever set it", %{conn: conn, deployment: dep} do
      view = open(conn, dep)

      for secret <- ~w(operator-secret platform-secret catalog-secret),
          do: refute(render(view) =~ secret)

      assert has_element?(view, "#env-var-MODE", "production")
      assert has_element?(view, "#env-var-TZ", "UTC")
      refute has_element?(view, "#env-show-MODE")

      for {key, secret} <- [
            {"API_KEY", "operator-secret"},
            {"DB_PASSWORD", "platform-secret"},
            {"SMTP_PASS", "catalog-secret"}
          ] do
        click(view, "#env-show-#{key}")
        assert has_element?(view, "#env-var-#{key}", secret)
        assert has_element?(view, ~s(#env-show-#{key}[aria-label="Hide #{key}"]))

        click(view, "#env-show-#{key}")
        refute render(view) =~ secret
      end
    end

    test "says who set each, and what the catalog says where that is not used", %{
      conn: conn,
      deployment: dep
    } do
      view = open(conn, dep)
      assert has_element?(view, "#env-var-API_KEY", "Set here")
      assert has_element?(view, "#env-var-DB_PASSWORD", "HIAB")
      assert has_element?(view, "#env-var-TZ", "Catalog")
      assert has_element?(view, "#env-var-MODE", "Catalog: default")
    end

    test "leaving the tab hides what was shown", %{conn: conn, deployment: dep} do
      view = open(conn, dep)
      click(view, "#env-show-API_KEY")
      render_click(view, "switch_tab", %{"tab" => "overview"})
      render_click(view, "switch_tab", %{"tab" => "environment"})
      refute render(view) =~ "operator-secret"
    end

    test "a value that cannot be read says so, and Show is not offered", %{conn: conn} do
      dep =
        insert(:deployment,
          env_vars: [%EnvVar{key: "LOST", value: "from-another-key", origin: :operator}]
        )

      view = open(conn, dep)
      assert has_element?(view, "#env-var-LOST", "Cannot be read")
      refute has_element?(view, "#env-show-LOST")
      refute render(view) =~ "from-another-key"

      # The event by itself is answered with the name, and no value.
      render_click(view, "toggle_saved_env", %{"key" => "LOST"})
      assert has_element?(view, "#flash-error", "LOST")
      refute render(view) =~ "from-another-key"
    end
  end

  describe "a member" do
    test "is not offered Show, and is refused it", %{conn: conn, deployment: dep} do
      member = insert(:user, role: :member)
      view = conn |> log_in_user(member) |> open(dep)

      assert has_element?(view, "#env-var-API_KEY", Homelab.SecretKeys.mask())
      refute has_element?(view, "#env-show-API_KEY")

      for {event, params} <- [
            {"toggle_saved_env", %{"key" => "API_KEY"}},
            {"start_env_edit", %{}},
            {"toggle_env_visibility", %{"secret" => "0"}}
          ] do
        render_hook(view, event, params)
        assert has_element?(view, "#flash-error", "Only an administrator")
        refute render(view) =~ "operator-secret"
      end
    end
  end

  describe "editing" do
    test "a saved secret is an empty input until it is shown", %{conn: conn, deployment: dep} do
      view = edit(conn, dep)

      for id <- [0, 1, 3] do
        assert has_element?(
                 view,
                 ~s|#env-value-#{id}[type="password"][placeholder="(unchanged)"]|
               )

        refute has_element?(view, "#env-value-#{id}[value]:not([value=''])")
      end

      refute render(view) =~ ~r/operator-secret|platform-secret|catalog-secret/

      click(view, "#env-row-0 [phx-click=toggle_env_visibility]")
      assert has_element?(view, ~s(#env-value-0[type="text"][value="operator-secret"]))
      # Showing one is no change.
      refute has_element?(view, "#env-savebar")

      click(view, "#env-row-0 [phx-click=toggle_env_visibility]")
      refute render(view) =~ "operator-secret"
    end

    test "saving keeps every secret that was left empty", %{conn: conn, deployment: dep} do
      before = var(dep, "API_KEY").value
      view = edit(conn, dep)
      type(view, "2", "staging")

      assert save(view) =~ "Environment updated"

      assert env_of(dep) == %{
               "API_KEY" => "operator-secret",
               "DB_PASSWORD" => "platform-secret",
               "MODE" => "staging"
             }

      assert var(dep, "API_KEY").value == before
      assert var(dep, "DB_PASSWORD").origin == :platform
    end

    test "typing over a secret replaces it, without showing it first", %{
      conn: conn,
      deployment: dep
    } do
      view = edit(conn, dep)
      type(view, "0", "typed-secret")
      assert has_element?(view, "#env-savebar", "API_KEY changed")
      save(view)

      assert env_of(dep)["API_KEY"] == "typed-secret"
      refute render(view) =~ "typed-secret"
    end

    # An empty input keeps a secret; an empty value is still one that can be chosen.
    test "a secret that is shown can be emptied", %{conn: conn, deployment: dep} do
      view = edit(conn, dep)
      click(view, "#env-row-0 [phx-click=toggle_env_visibility]")
      type(view, "0", "")
      assert has_element?(view, "#env-savebar", "API_KEY changed")
      save(view)
      assert env_of(dep)["API_KEY"] == ""
    end

    # Show is answered after the browser sent the form: its input was still empty.
    test "typing elsewhere while a secret is on its way does not empty it", %{
      conn: conn,
      deployment: dep
    } do
      view = edit(conn, dep)
      click(view, "#env-row-0 [phx-click=toggle_env_visibility]")

      render_hook(view, "env_change", %{
        "env" => %{
          "0" => %{"key" => "API_KEY", "value" => ""},
          "2" => %{"key" => "MODE", "value" => "staging", "known" => "1"}
        }
      })

      refute has_element?(view, "#env-savebar", "API_KEY changed")
      assert has_element?(view, ~s(#env-value-0[value="operator-secret"]))
      save(view)
      assert %{"API_KEY" => "operator-secret", "MODE" => "staging"} = env_of(dep)
    end

    test "a required variable says so, and can be changed but not removed or renamed", %{
      conn: conn
    } do
      dep =
        insert(:deployment,
          status: :running,
          external_id: "c4",
          app_template: insert(:app_template, default_env: %{}, required_env: ["DEBUG"]),
          env_vars: env_vars(%{"DEBUG" => "1", "OTHER" => "x"}, origin: :compose)
        )

      view = open(conn, dep)
      assert has_element?(view, "#env-var-DEBUG", "Required")
      refute has_element?(view, "#env-var-OTHER", "Required")

      click(view, "#env-edit")
      assert has_element?(view, "#env-key-0[readonly]")
      refute has_element?(view, "#env-remove-0")
      assert has_element?(view, "#env-remove-1")

      type(view, "0", "")
      save(view)
      assert env_of(dep) == %{"DEBUG" => "", "OTHER" => "x"}
    end

    test "the save bar names each kind of change", %{conn: conn, deployment: dep} do
      view = edit(conn, dep)
      type(view, "2", "staging")
      click(view, "#env-secret-2")
      click(view, "#env-secret-0")
      click(view, "#env-add-var")

      view
      |> form("#env-form", %{"env" => %{"5" => %{"key" => "NEW", "value" => "x"}}})
      |> render_change()

      for change <- [
            "MODE changed",
            "MODE marked secret",
            "API_KEY no longer secret",
            "NEW added"
          ],
          do: assert(has_element?(view, "#env-savebar", change))

      click(view, "#env-remove-0")
      assert has_element?(view, "#env-savebar", "API_KEY removed")
      refute has_element?(view, "#env-savebar", "API_KEY no longer secret")

      save(view)

      assert env_of(dep) == %{
               "DB_PASSWORD" => "platform-secret",
               "MODE" => "staging",
               "NEW" => "x"
             }

      assert %{secret: true} = var(dep, "MODE")
      # A new variable is secret unless it is said not to be.
      assert %{secret: true, origin: :operator} = var(dep, "NEW")
    end

    test "marking a variable is saved without replacing the container", %{
      conn: conn,
      deployment: dep
    } do
      view = edit(conn, dep)
      click(view, "#env-secret-2")
      refute has_element?(view, "#env-savebar", "Recreates the container")

      save(view)
      assert has_element?(view, "#flash-info", "Environment updated.")
      assert var(dep, "MODE").secret
      assert releases() == 0
      assert has_element?(view, "#env-var-MODE", Homelab.SecretKeys.mask())
    end

    test "a change that reaches the container says so, and deploys it", %{
      conn: conn,
      deployment: dep
    } do
      view = edit(conn, dep)
      type(view, "2", "staging")
      assert has_element?(view, "#env-savebar", "Recreates the container")
      save(view)
      assert releases() == 1
    end

    test "a renamed secret keeps its value", %{conn: conn, deployment: dep} do
      view = edit(conn, dep)

      view
      |> form("#env-form", %{"env" => %{"0" => %{"key" => "NEW_KEY", "value" => ""}}})
      |> render_change()

      assert has_element?(view, "#env-savebar", "API_KEY renamed to NEW_KEY")
      save(view)
      assert env_of(dep)["NEW_KEY"] == "operator-secret"
      refute is_map_key(env_of(dep), "API_KEY")
    end

    test "a variable of the catalog goes back to the catalog's value", %{
      conn: conn,
      deployment: dep
    } do
      view = edit(conn, dep)
      assert has_element?(view, "#env-remove-2", "Reset to default")
      click(view, "#env-remove-2")

      assert has_element?(view, ~s(#env-value-2[value="default"]))
      assert has_element?(view, "#env-savebar", "MODE reset to default")
      save(view)
      refute is_map_key(env_of(dep), "MODE")
      assert has_element?(view, "#env-var-MODE", "default")
    end

    test "a value with several lines keeps them", %{conn: conn} do
      dep =
        insert(:deployment,
          status: :running,
          external_id: "c2",
          env_vars:
            env_vars(%{"MODE" => "a"}) ++
              env_vars(%{"PEM" => @pem, "OTHER_PEM" => @pem}, secret: true)
        )

      rows = dep.id |> Homelab.Deployments.get_deployment!() |> Environment.rows()
      id = to_string(Enum.find_index(rows, &(&1.key == "PEM")))
      mode = to_string(Enum.find_index(rows, &(&1.key == "MODE")))

      view = edit(conn, dep)
      click(view, "#env-row-#{id} [phx-click=toggle_env_visibility]")
      assert has_element?(view, "textarea#env-value-#{id}", "second line")

      # A browser sends the lines of a textarea with carriage returns.
      view
      |> form("#env-form", %{
        "env" => %{
          id => %{"value" => String.replace(@pem, "\n", "\r\n")},
          mode => %{"value" => "b"}
        }
      })
      |> render_change()

      refute has_element?(view, "#env-savebar", "PEM changed")
      save(view)
      assert %{"PEM" => @pem, "OTHER_PEM" => @pem, "MODE" => "b"} = env_of(dep)
    end

    test "a value that cannot be read is replaced by typing one", %{conn: conn} do
      dep =
        insert(:deployment,
          status: :running,
          external_id: "c3",
          app_template: insert(:app_template, default_env: %{}),
          env_vars: [%EnvVar{key: "LOST", value: "from-another-key", origin: :operator}]
        )

      view = edit(conn, dep)
      assert has_element?(view, ~s|#env-value-0[placeholder="(cannot be read)"]|)
      type(view, "0", "again")
      save(view)
      assert env_of(dep) == %{"LOST" => "again"}
    end
  end

  describe "a variable HIAB set" do
    test "cannot be typed over before it is unlocked, by the page or past it", %{
      conn: conn,
      deployment: dep
    } do
      view = edit(conn, dep)
      assert has_element?(view, "#env-value-1[readonly]")
      assert has_element?(view, "#env-key-1[readonly]")

      render_hook(view, "env_change", %{"env" => %{"1" => %{"value" => "typed-anyway"}}})
      refute has_element?(view, "#env-savebar")

      render_hook(view, "save_env", %{"env" => %{"1" => %{"value" => "typed-anyway"}}})
      assert env_of(dep)["DB_PASSWORD"] == "platform-secret"
    end

    test "is changed after a warning, and is the operator's from then on", %{
      conn: conn,
      deployment: dep
    } do
      view = edit(conn, dep)
      click(view, "#env-unlock-1")

      assert has_element?(
               view,
               "#env-platform-warning",
               "Set by HIAB. Changing it can break this app."
             )

      refute has_element?(view, "#env-platform-shared")

      click(view, "#env-platform-cancel")
      refute has_element?(view, "#env-platform-dialog")
      assert has_element?(view, "#env-value-1[readonly]")

      click(view, "#env-unlock-1")
      click(view, "#env-platform-confirm")
      refute has_element?(view, "#env-value-1[readonly]")

      type(view, "1", "rotated")
      save(view)
      assert env_of(dep)["DB_PASSWORD"] == "rotated"
      assert var(dep, "DB_PASSWORD").origin == :operator
      assert has_element?(view, "#env-var-DB_PASSWORD", "Set here")
    end

    test "is removed after the same warning", %{conn: conn, deployment: dep} do
      view = edit(conn, dep)
      click(view, "#env-remove-1")
      assert has_element?(view, "#env-platform-warning")
      assert has_element?(view, "#env-row-1")

      click(view, "#env-platform-confirm")
      refute has_element?(view, "#env-row-1")
      assert has_element?(view, "#env-savebar", "DB_PASSWORD removed")
      save(view)
      refute is_map_key(env_of(dep), "DB_PASSWORD")
    end

    test "names the database that has the same password", %{
      conn: conn,
      deployment: dep,
      tenant: tenant
    } do
      insert(:deployment,
        tenant: tenant,
        app_template: insert(:app_template, name: "Notes database"),
        env_vars: env_vars(%{"MYSQL_PASSWORD" => "platform-secret"}, origin: :platform)
      )

      view = edit(conn, dep)
      click(view, "#env-unlock-1")
      assert has_element?(view, "#env-platform-shared", "Notes database uses the same password.")
      refute render(view) =~ "platform-secret"
    end
  end
end
