defmodule Homelab.ComputeAgent.InstallTest do
  @moduledoc "What is accepted as an answer before compute-agent-server is installed."
  use Homelab.DataCase, async: true

  import Homelab.Factory

  alias Homelab.ComputeAgent.{Install, Roles}

  @answers %{
    "space" => "new",
    "domain" => "fleet.example.test",
    "oidc_client_id" => "7",
    "oidc_client_secret" => "shh",
    "admin_permission" => "delete"
  }

  defp changeset(attrs), do: Install.changeset(Install.new(), Map.merge(@answers, attrs))
  defp errors(attrs), do: errors_on(changeset(attrs))

  test "suggests a new space, a free address and aut.hair" do
    insert(:deployment, domain: "compute-agent.homelab.local")

    assert %{
             space: "new",
             domain: "compute-agent-2.homelab.local",
             oidc_issuer: "https://aut.hair",
             agent_token: nil
           } = Install.new()

    assert errors(%{}) == %{}
  end

  test "needs the client and who administers it, but no token" do
    assert %{oidc_client_id: [_], oidc_client_secret: [_], admin_permission: [_]} =
             errors(%{
               "oidc_client_id" => "",
               "oidc_client_secret" => "",
               "admin_permission" => " "
             })

    assert errors(%{"agent_token" => " "}) == %{}
  end

  test "a token is taken without the spaces around it" do
    changeset = changeset(%{"agent_token" => " they-have\n"})
    assert Ecto.Changeset.get_field(changeset, :agent_token) == "they-have"
  end

  test "refuses a taken address, an issuer without https and a space that has it" do
    insert(:deployment, domain: "taken.example.test")
    taken = insert(:tenant)

    insert(:deployment,
      tenant: taken,
      app_template: insert(:app_template, source: Roles.source())
    )

    assert %{domain: [_]} = errors(%{"domain" => "taken.example.test"})
    assert %{oidc_issuer: [_]} = errors(%{"oidc_issuer" => "http://aut.hair"})
    assert %{space: [_]} = errors(%{"space" => to_string(taken.id)})
  end

  test "gives the address the client has to allow" do
    assert Install.redirect_addresses("fleet.example.test") ==
             [{"Redirect address", "https://fleet.example.test/auth/callback"}]

    assert Install.redirect_addresses("fleet") == []
  end
end
