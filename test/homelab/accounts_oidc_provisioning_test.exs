defmodule Homelab.AccountsOidcProvisioningTest do
  @moduledoc """
  `get_or_create_from_oidc/1` inserted a user for ANY unseen `sub`. No allowlist, no
  email-domain check, no group or claim requirement, no first-user-only gate — whoever
  the issuer would mint a token for got an account here.

  On its own that is a shared-issuer problem (a public Google or GitHub OIDC app means
  the entire internet can sign in). Combined with the role enum being unenforced, it
  meant any such account arrived with full control of the box.

  These tests are `async: false`: `Homelab.Settings` caches in a global ETS table that
  does not roll back with the SQL sandbox.
  """
  use Homelab.DataCase, async: false

  alias Homelab.Accounts
  alias Homelab.Settings

  import ExUnit.CaptureLog
  import Homelab.Factory

  setup do
    Settings.reset_cache()
    on_exit(&Settings.reset_cache/0)
    :ok
  end

  defp oidc(sub, email), do: %{"sub" => sub, "email" => email, "name" => "Someone"}

  describe "the first user" do
    test "is provisioned, and is an administrator" do
      assert {:ok, user} = Accounts.get_or_create_from_oidc(oidc("first", "owner@example.com"))
      assert user.role == :admin
    end

    test "is only the first — the second unknown sub is refused" do
      assert {:ok, _} = Accounts.get_or_create_from_oidc(oidc("first", "owner@example.com"))

      log =
        capture_log(fn ->
          assert {:error, :not_allowed} =
                   Accounts.get_or_create_from_oidc(oidc("second", "stranger@example.com"))
        end)

      assert log =~ ~s(OIDC provisioning refused for sub="second")

      assert length(Accounts.list_users()) == 1
    end

    test "does not become an administrator by accident once one exists" do
      insert(:user, role: :admin)
      Settings.set("oidc_allowed_emails", "later@example.com")

      assert {:ok, user} = Accounts.get_or_create_from_oidc(oidc("later", "later@example.com"))
      assert user.role == :member
    end
  end

  # Break-glass is how an install is entered before its issuer works, so it runs before
  # anyone has signed in.
  describe "the first person, after a break-glass sign-in" do
    setup do
      {:ok, breakglass} = Accounts.get_or_create_breakglass_admin()
      %{breakglass: breakglass}
    end

    test "is an administrator, and the break-glass admin stays one", %{breakglass: breakglass} do
      assert {:ok, user} = Accounts.get_or_create_from_oidc(oidc("first", "owner@example.com"))

      assert user.role == :admin
      assert user.id != breakglass.id
      assert Accounts.get_user(breakglass.id).role == :admin
    end

    test "is only the first — the next unknown sub is refused" do
      assert {:ok, _} = Accounts.get_or_create_from_oidc(oidc("first", "owner@example.com"))

      log =
        capture_log(fn ->
          assert {:error, :not_allowed} =
                   Accounts.get_or_create_from_oidc(oidc("second", "stranger@example.com"))
        end)

      assert log =~ ~s(OIDC provisioning refused for sub="second")
    end

    test "counts whatever label break-glass was used under" do
      {:ok, _} = Accounts.get_or_create_breakglass_admin("ops")

      assert {:ok, user} = Accounts.get_or_create_from_oidc(oidc("first", "owner@example.com"))
      assert user.role == :admin
    end
  end

  describe "the first person, after a service account" do
    test "is an administrator" do
      {:ok, _} = Accounts.get_or_create_service_account(%{"client_id" => "agent"})

      assert {:ok, user} = Accounts.get_or_create_from_oidc(oidc("first", "owner@example.com"))
      assert user.role == :admin
    end
  end

  describe "the first person, with an allowlist set" do
    setup do
      {:ok, _} = Accounts.get_or_create_breakglass_admin()
      Settings.set("oidc_allowed_emails", "owner@example.com")
      :ok
    end

    test "is an administrator when they are on it" do
      assert {:ok, user} = Accounts.get_or_create_from_oidc(oidc("first", "owner@example.com"))
      assert user.role == :admin
    end

    test "is refused when they are not, and does not use up the first sign-in" do
      log =
        capture_log(fn ->
          assert {:error, :not_allowed} =
                   Accounts.get_or_create_from_oidc(oidc("eve", "eve@attacker.example"))
        end)

      assert log =~ ~s(OIDC provisioning refused for sub="eve")

      assert {:ok, user} = Accounts.get_or_create_from_oidc(oidc("first", "owner@example.com"))
      assert user.role == :admin
    end
  end

  describe "a known sub" do
    test "is always let through — the gate is about provisioning, not sign-in" do
      insert(:user, role: :admin)
      insert(:user, sub: "known", email: "known@example.com", role: :member)

      assert {:ok, user} =
               Accounts.get_or_create_from_oidc(%{
                 "sub" => "known",
                 "email" => "known@example.com",
                 "name" => "Renamed"
               })

      assert user.name == "Renamed"
      # An existing member is not promoted by signing in again — not while the instance
      # already has an administrator, anyway. See "an instance with no administrator".
      assert user.role == :member
    end
  end

  describe "an instance with no administrator" do
    # Signing in does NOT repair it. An earlier draft promoted the oldest account here,
    # to spare an instance that predates role enforcement from needing a break-glass
    # token. That was declined: an instance must never silently grant admin on sign-in.
    # Break-glass is the recovery path, and `get_or_create_breakglass_admin/1` inserts
    # with role: :admin, so it is a real one.
    #
    # The first-user rule below is a different thing and stays — that is fresh-install
    # bootstrap, not repair of an existing instance.
    test "is left exactly as it is when someone signs in" do
      first = insert(:user, sub: "first", role: :member)
      second = insert(:user, sub: "second", role: :member)

      assert {:ok, _} = Accounts.get_or_create_from_oidc(oidc("second", second.email))

      assert Accounts.get_user(first.id).role == :member
      assert Accounts.get_user(second.id).role == :member
      assert Accounts.list_admins() == []
    end
  end

  describe "the allowlist" do
    setup do
      insert(:user, role: :admin)
      :ok
    end

    test "admits an exact email" do
      Settings.set("oidc_allowed_emails", "alice@example.com, bob@example.com")

      assert {:ok, _} = Accounts.get_or_create_from_oidc(oidc("bob", "bob@example.com"))

      log =
        capture_log(fn ->
          assert {:error, :not_allowed} =
                   Accounts.get_or_create_from_oidc(oidc("eve", "eve@evil.com"))
        end)

      assert log =~ ~s(OIDC provisioning refused for sub="eve")
    end

    test "admits a whole domain written with a leading @" do
      Settings.set("oidc_allowed_emails", "@example.com")

      assert {:ok, _} = Accounts.get_or_create_from_oidc(oidc("carol", "carol@example.com"))

      log =
        capture_log(fn ->
          assert {:error, :not_allowed} =
                   Accounts.get_or_create_from_oidc(
                     oidc("mallory", "mallory@example.com.evil.com")
                   )
        end)

      assert log =~ ~s(OIDC provisioning refused for sub="mallory")
    end

    test "is case-insensitive and tolerates newline-separated entries" do
      Settings.set("oidc_allowed_emails", "Alice@Example.com\n@Other.Org\n")

      assert {:ok, _} = Accounts.get_or_create_from_oidc(oidc("alice", "ALICE@example.com"))
      assert {:ok, _} = Accounts.get_or_create_from_oidc(oidc("dave", "dave@OTHER.org"))
    end

    test "refuses a claim with no usable email rather than guessing" do
      Settings.set("oidc_allowed_emails", "@example.com")

      log =
        capture_log(fn ->
          assert {:error, :not_allowed} =
                   Accounts.get_or_create_from_oidc(%{"sub" => "no-email", "name" => "Nobody"})
        end)

      assert log =~ ~s(OIDC provisioning refused for sub="no-email")
    end
  end

  describe "the explicit opt-in" do
    test "restores the old any-subject behaviour when an operator asks for it" do
      insert(:user, role: :admin)
      Settings.set("oidc_auto_provision", "true")

      assert {:ok, user} = Accounts.get_or_create_from_oidc(oidc("anyone", "anyone@example.com"))
      assert user.role == :member
    end

    test "any other value leaves the gate shut" do
      insert(:user, role: :admin)
      Settings.set("oidc_auto_provision", "false")

      log =
        capture_log(fn ->
          assert {:error, :not_allowed} =
                   Accounts.get_or_create_from_oidc(oidc("anyone", "anyone@example.com"))
        end)

      assert log =~ ~s(OIDC provisioning refused for sub="anyone")
    end
  end
end
