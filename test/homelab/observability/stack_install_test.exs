defmodule Homelab.Observability.StackInstallTest do
  @moduledoc """
  What is asked before the stack is installed. `StacksTest` covers the install itself.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.Observability.{StackInstall, StackRoles, Stacks}

  defp errors(attrs), do: errors_on(StackInstall.changeset(StackInstall.new(), attrs))

  describe "what HIAB suggests" do
    test "is a new space, 30 days and Grafana under the base domain" do
      assert %{space: "new", retention_days: 30, grafana_domain: "grafana.homelab.local"} =
               StackInstall.new()

      assert StackInstall.changeset(StackInstall.new(), %{}).valid?
    end

    test "is an address no app has, as its own or as an additional one" do
      insert(:deployment, domain: "grafana.homelab.local")
      assert StackInstall.new().grafana_domain == "grafana-2.homelab.local"

      insert(:deployment, additional_domains: [%{"host" => "grafana-2.homelab.local"}])
      assert StackInstall.new().grafana_domain == "grafana-3.homelab.local"
    end

    test "is a space whose name is free" do
      assert StackInstall.new_space() == %{slug: "observability", name: "Observability"}

      insert(:tenant, slug: "observability")
      assert StackInstall.new_space() == %{slug: "observability-2", name: "Observability 2"}
    end
  end

  describe "Grafana's address" do
    test "is stored the way every hostname is" do
      changeset =
        StackInstall.changeset(StackInstall.new(), %{
          "grafana_domain" => " https://Graphs.Example.test/login "
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :grafana_domain) == "graphs.example.test"
    end

    test "can be left out" do
      changeset = StackInstall.changeset(StackInstall.new(), %{"grafana_domain" => ""})
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :grafana_domain) == nil
    end

    test "has to be a hostname" do
      assert errors(%{"grafana_domain" => "grafana"}) == %{
               grafana_domain: ["is not a valid hostname"]
             }
    end

    test "is refused when another app has it, naming the app" do
      wiki = insert(:app_template, name: "Wiki")
      insert(:deployment, app_template: wiki, domain: "wiki.example.test")

      assert errors(%{"grafana_domain" => "wiki.example.test"}) ==
               %{grafana_domain: ["is in use by Wiki"]}
    end
  end

  test "only the offered times are kept" do
    for days <- StackInstall.retention_days(),
        do: assert(errors(%{"retention_days" => to_string(days)}) == %{})

    assert errors(%{"retention_days" => "3650"}) == %{retention_days: ["is invalid"]}
  end

  test "a space with the apps of an unlinked stack is not offered, and is refused" do
    free = insert(:tenant, name: "Media")
    used = insert(:tenant, name: "Old stack")

    insert(:deployment,
      tenant: used,
      app_template: insert(:app_template, source: StackRoles.source())
    )

    assert StackInstall.space_options() == [
             {"New space: Observability", "new"},
             {"Media", to_string(free.id)}
           ]

    assert Enum.map(Stacks.installable_spaces(), & &1.id) == [free.id]
    assert errors(%{"space" => to_string(free.id)}) == %{}

    for id <- [to_string(used.id), "0", "media"] do
      assert errors(%{"space" => id}) == %{space: ["is not a space the stack can go into"]}
    end
  end

  test "a refused answer installs nothing and returns the form" do
    assert {:error, %Ecto.Changeset{data: %StackInstall{}, action: :insert}} =
             StackInstall.run(%{"grafana_domain" => "grafana"}, nil)

    assert Stacks.get() == nil
  end
end
