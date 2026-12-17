defmodule HomelabWeb.RouteAccessTest do
  @moduledoc """
  `HomelabWeb.RouteAccess.can_open?/2` answers from the router: a path behind the admin
  pipeline is open to an administrator only, every other route to any signed-in user, and a
  path with no route raises.
  """
  use ExUnit.Case, async: true

  alias Homelab.Accounts.User
  alias HomelabWeb.RouteAccess

  @admin %User{role: :admin}
  @member %User{role: :member}

  test "the admin pages are open to an administrator only" do
    for path <- ~w(/apps /spaces /spaces/7 /settings /settings/export /catalog /workbench
                   /storage /containers /deploy/new) do
      assert RouteAccess.can_open?(@admin, path), "#{path} closed to an administrator"
      refute RouteAccess.can_open?(@member, path), "#{path} open to a member"
      refute RouteAccess.can_open?(nil, path), "#{path} open to nobody signed in"
    end
  end

  test "the member pages are open to a member and an administrator" do
    for path <- ~w(/ /deployments/7 /domains /backups /activity /telemetry) do
      assert RouteAccess.can_open?(@admin, path), "#{path} closed to an administrator"
      assert RouteAccess.can_open?(@member, path), "#{path} closed to a member"
    end
  end

  test "raises for a path with no route" do
    assert_raise ArgumentError, ~r/no GET route matches "\/no-such-page"/, fn ->
      RouteAccess.can_open?(@admin, "/no-such-page")
    end
  end
end
