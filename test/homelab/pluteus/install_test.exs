defmodule Homelab.Pluteus.InstallTest do
  @moduledoc "What is accepted as an answer before Pluteus is installed."
  use Homelab.DataCase, async: true

  import Homelab.Factory

  alias Homelab.Pluteus.{Install, Roles}

  @answers %{
    "space" => "new",
    "domain" => "media.example.test",
    "oidc_client_id" => "pluteus",
    "oidc_client_secret" => "shh"
  }

  defp errors(attrs) do
    changeset = Install.changeset(Install.new(), Map.merge(@answers, attrs))
    assert changeset.valid? == (errors_on(changeset) == %{})
    errors_on(changeset)
  end

  defp folders(folders), do: errors(%{"folders" => folders})

  test "suggests a new space, a free address and aut.hair" do
    insert(:deployment, domain: "pluteus.homelab.local")

    assert %{space: "new", domain: "pluteus-2.homelab.local", oidc_issuer: "https://aut.hair"} =
             Install.new()

    assert errors(%{}) == %{}
  end

  test "needs the client's id and secret" do
    assert %{oidc_client_id: [_], oidc_client_secret: [_]} =
             errors(%{"oidc_client_id" => "", "oidc_client_secret" => " "})
  end

  test "refuses an address that is not a hostname or that another app has" do
    insert(:deployment, domain: "taken.example.test")
    assert %{domain: [_]} = errors(%{"domain" => "media"})
    assert %{domain: [_]} = errors(%{"domain" => "taken.example.test"})
  end

  test "refuses an issuer that is not an https address" do
    for issuer <- ["aut.hair", "http://aut.hair", "https://"],
        do: assert(%{oidc_issuer: [_]} = errors(%{"oidc_issuer" => issuer}), issuer)

    assert errors(%{"oidc_issuer" => "https://login.example.test/realms/home"}) == %{}
  end

  test "refuses a space that has Pluteus or is not there" do
    free = insert(:tenant)
    taken = insert(:tenant)

    insert(:deployment,
      tenant: taken,
      app_template: insert(:app_template, source: Roles.source())
    )

    assert errors(%{"space" => to_string(free.id)}) == %{}
    assert %{space: [_]} = errors(%{"space" => to_string(taken.id)})
    assert %{space: [_]} = errors(%{"space" => "0"})

    values = for {_label, value} <- Install.space_options(), do: value
    assert to_string(free.id) in values
    refute to_string(taken.id) in values
  end

  test "refuses a folder with a bad name, a relative path or no days" do
    assert folders([%{"name" => "music", "host_path" => "/srv/music"}]) == %{}

    assert %{folders: [%{name: [_], host_path: [_], days: [_]}]} =
             folders([%{"name" => "My Music", "host_path" => "srv/music", "days" => "0"}])

    for path <- ["/", "music", ""],
        do:
          assert(
            %{folders: [%{host_path: [_]}]} = folders([%{"name" => "a", "host_path" => path}])
          )
  end

  test "refuses a folder name that is used twice" do
    music = %{"name" => "music", "host_path" => "/srv/music"}
    assert %{folders: [%{}, %{name: ["is used by another folder"]}]} = folders([music, music])
  end

  test "gives the addresses the client has to allow" do
    assert Install.redirect_addresses("media.example.test") == [
             {"Redirect address", "https://media.example.test/auth/callback"},
             {"Post-logout address", "https://media.example.test/auth/signed-out"}
           ]

    assert Install.redirect_addresses("media") == []
    assert Install.redirect_addresses(nil) == []
  end
end
