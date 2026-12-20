defmodule Homelab.Observability.StackLinkTest do
  @moduledoc """
  What is asked before a stack is made of apps that are there already.
  `Homelab.Observability.StacksLinkTest` covers the linking itself.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Observability.{Stack, StackLink, StackMember, StackRoles, Stacks}

  setup do: %{space: insert(:tenant, name: "TraceLager", slug: "tracelager")}

  defp app!(space, image, attrs \\ %{}) do
    template = insert(:app_template, image: image, volumes: [])

    insert(
      :deployment,
      Map.merge(%{tenant: space, app_template: template, domain: nil}, Map.new(attrs))
    )
  end

  defp made_by_hiab!(space, role),
    do:
      insert(:deployment,
        tenant: space,
        app_template: insert(:app_template, StackRoles.template(role)),
        domain: nil
      )

  defp chosen(changeset), do: Ecto.Changeset.apply_changes(changeset)
  defp all(value), do: Map.new(StackRoles.all(), &{to_string(StackLink.app_field(&1)), value})

  describe "the spaces and apps to choose from" do
    test "are those with an app that plays a role", %{space: space} do
      assert StackLink.spaces() == []

      app!(insert(:tenant), "postgres:17")
      app!(insert(:tenant, status: :suspended), "grafana/grafana:13.0.2")
      assert StackLink.spaces() == []

      logs = app!(space, "victoriametrics/victoria-logs:v1.56.0")
      assert Enum.map(StackLink.spaces(), & &1.id) == [space.id]
      assert %{logs: %{own: nil, apps: [%{id: id}]}} = StackLink.candidates(space.id)
      assert id == logs.id
    end

    test "go by the image an app runs, not the one its template has", %{space: space} do
      app = app!(space, "postgres:17", image_override: "grafana/grafana-enterprise:13.0.2")
      assert %{dashboards: %{apps: [%{id: id}]}} = StackLink.candidates(space.id)
      assert id == app.id
    end

    test "tell the ones HIAB made from the others", %{space: space} do
      own = made_by_hiab!(space, :metrics)
      theirs = app!(space, "victoriametrics/victoria-metrics:v1.151.0")

      assert %{metrics: %{own: %{id: own_id}, apps: [%{id: their_id}]}} =
               StackLink.candidates(space.id)

      assert {own_id, their_id} == {own.id, theirs.id}
    end

    # It has no name of its own on the space's network.
    test "leave out an app that shares another's network or the host's", %{space: space} do
      vpn = app!(space, "qmcgaw/gluetun:v3")
      app!(space, "grafana/grafana:13.0.2", network_parent_id: vpn.id)

      app!(space, "victoriametrics/victoria-logs:v1.56.0", exposure_mode_override: "host_network")

      assert StackLink.spaces() == []
    end
  end

  describe "what HIAB suggests" do
    test "is to keep every app there and add the rest", %{space: space} do
      grafana = app!(space, "grafana/grafana:13.0.2")
      vmagent = app!(space, "victoriametrics/vmagent:v1.151.0")
      link = StackLink.new(space.id)

      assert StackLink.changeset(link, %{}).valid?
      assert StackLink.replaced(link) == []
      refute StackLink.makes_grafana?(link)
      assert StackLink.makes_store?(link)
      assert link.scraper_app == to_string(vmagent.id)

      # HIAB cannot share a vmagent, so its own runs beside it.
      assert StackLink.parts(link) ==
               Map.new(StackRoles.all(), &{&1, :own})
               |> Map.put(:dashboards, {:use, grafana.id})
    end

    test "is the app HIAB made where there is one", %{space: space} do
      made_by_hiab!(space, :metrics)
      app!(space, "victoriametrics/victoria-metrics:v1.151.0")
      assert StackLink.new(space.id).metrics_app == "own"
    end

    test "for a stack is the stack as it is", %{space: space} do
      grafana = app!(space, "grafana/grafana:13.0.2")
      metrics = made_by_hiab!(space, :metrics)
      stack = Repo.insert!(%Stack{tenant_id: space.id, retention_days: 45})

      for {role, app} <- [dashboards: grafana, metrics: metrics],
          do: Repo.insert!(%StackMember{stack_id: stack.id, deployment_id: app.id, role: role})

      link = StackLink.of_stack(Stacks.get())

      assert {link.space, link.retention_days} == {to_string(space.id), 45}
      assert {link.dashboards_app, link.metrics_app} == {to_string(grafana.id), "own"}
      assert link.logs_app == "none"
      assert 45 in StackLink.retention_options(link)
    end
  end

  describe "replacing" do
    setup %{space: space} do
      %{
        grafana: app!(space, "grafana/grafana:12.4.0", domain: "graphs.example.test"),
        metrics: app!(space, "victoriametrics/victoria-metrics:v1.151.0")
      }
    end

    test "deletes the app for HIAB's, and only while it is chosen", context do
      %{space: space, grafana: grafana, metrics: metrics} = context
      link = StackLink.new(space.id)

      changeset =
        StackLink.change(link, %{"dashboards_action" => "replace", "metrics_action" => "replace"})

      assert changeset.valid?

      assert Enum.map(StackLink.replaced(chosen(changeset)), & &1.id) ==
               [metrics.id, grafana.id]

      assert StackLink.parts(chosen(changeset)).dashboards == {:own, replacing: grafana.id}

      changeset =
        StackLink.change(link, %{"dashboards_action" => "replace", "dashboards_app" => "own"})

      assert StackLink.replaced(chosen(changeset)) == []
      assert StackLink.parts(chosen(changeset)).dashboards == :own
    end

    test "gives Grafana the address of the one it replaces, until one is typed",
         %{space: space} do
      link = StackLink.new(space.id)
      assert link.grafana_domain == "grafana.homelab.local"

      changeset = StackLink.change(link, %{"dashboards_action" => "replace"})
      assert changeset.valid?
      assert chosen(changeset).grafana_domain == "graphs.example.test"

      # The answers of the form go on from the changeset, as the page has them.
      again = Map.put(changeset.params, "metrics_action", "replace")
      changeset = StackLink.change(changeset.data, again)
      assert chosen(changeset).grafana_domain == "graphs.example.test"

      back = Map.put(changeset.params, "dashboards_action", "keep")

      assert chosen(StackLink.change(changeset.data, back)).grafana_domain ==
               "grafana.homelab.local"

      typed = Map.put(changeset.params, "grafana_domain", "mine.example.test")
      changeset = StackLink.change(changeset.data, typed)
      assert chosen(changeset).grafana_domain == "mine.example.test"

      back = Map.put(changeset.params, "dashboards_action", "keep")
      assert chosen(StackLink.change(changeset.data, back)).grafana_domain == "mine.example.test"
    end

    test "an address is only free when the app that has it is replaced", %{space: space} do
      taken = %{"dashboards_app" => "own", "grafana_domain" => "graphs.example.test"}

      assert %{grafana_domain: ["is in use by " <> _]} =
               errors_on(StackLink.change(StackLink.new(space.id), taken))
    end
  end

  describe "an answer that will not do" do
    setup %{space: space} do
      app!(space, "grafana/grafana:13.0.2")
      %{link: StackLink.new(space.id)}
    end

    test "leaves out an app another one needs, and is said of that one", %{link: link} do
      assert errors_on(StackLink.change(link, %{"metrics_app" => "none"})) == %{
               query_router_app: ["does not run without VictoriaMetrics"],
               rules_app: ["does not run without VictoriaMetrics"],
               scraper_app: ["does not run without VictoriaMetrics"],
               dashboards_app: ["does not run without VictoriaMetrics"]
             }

      alone = Map.put(all("none"), "metrics_app", "own")
      assert StackLink.change(link, alone).valid?
    end

    test "names no app at all", %{link: link} do
      assert errors_on(StackLink.change(link, all("none"))) == %{
               space: ["needs at least one app"]
             }
    end

    test "names an app of another space, or a space without any", %{link: link} do
      other = app!(insert(:tenant), "victoriametrics/victoria-logs:v1.56.0")

      assert errors_on(StackLink.change(link, %{"logs_app" => to_string(other.id)})) ==
               %{logs_app: ["is not in this space any more"]}

      for space <- [to_string(insert(:tenant).id), "0"],
          do:
            assert(
              errors_on(StackLink.change(link, %{"space" => space})) ==
                %{space: ["has no apps a stack can be made of"]}
            )
    end

    test "is not linked", %{link: link} do
      assert {:error, %Ecto.Changeset{data: %StackLink{}, action: :insert}} =
               StackLink.run(link, %{"metrics_app" => "none"}, nil)

      assert Stacks.get() == nil
    end
  end

  test "another space starts over with its own apps", %{space: space} do
    app!(space, "grafana/grafana:13.0.2")
    other = insert(:tenant)
    logs = app!(other, "victoriametrics/victoria-logs:v1.56.0")

    changeset =
      StackLink.change(StackLink.new(space.id), %{
        "space" => to_string(other.id),
        "dashboards_action" => "replace",
        "metrics_app" => "none"
      })

    assert changeset.valid?
    assert chosen(changeset) == StackLink.new(other.id)
    assert changeset.data.logs_app == to_string(logs.id)
  end

  test "every refusal is a sentence" do
    for reason <- [
          :not_in_a_container,
          {:apps_refused, ["Grafana is 11.4.0", "VictoriaLogs answered 404"]},
          :app_not_found,
          {:grafana, :data_in_container},
          {:release_in_flight, 1},
          :space_not_found,
          {:docker_unreachable, :econnrefused},
          :enospc
        ],
        do: assert(StackLink.describe(reason) =~ ~r/^[A-Z].*\.$/)

    assert StackLink.describe({:apps_refused, ["One", "Two"]}) == "One. Two."
  end
end
