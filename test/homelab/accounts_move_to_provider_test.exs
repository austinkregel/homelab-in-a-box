defmodule Homelab.AccountsMoveToProviderTest do
  @moduledoc "Whose account is whose when HIAB's sign-in moves to another provider."
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.{Accounts, Settings, SignInProvider}
  alias Homelab.Accounts.User
  alias Homelab.Test.FakeAuthentik

  defp userinfo(sub, email, extra \\ %{}),
    do: Map.merge(%{"sub" => sub, "email" => email, "name" => "Kim"}, extra)

  defp verified(sub, email), do: userinfo(sub, email, %{"email_verified" => true})

  describe "the person who moves it" do
    test "signed in, keeps their account whatever address they have there" do
      admin = insert(:user, sub: "old", email: "kim@example.com")

      assert {:ok, moved} =
               Accounts.move_to_provider(userinfo("new", "kim@example.org"), admin)

      assert moved.id == admin.id
      assert %User{sub: "new", email: "kim@example.org", role: :admin} = Repo.reload!(admin)
    end

    test "can't be a member" do
      member = insert(:user, role: :member)

      assert Accounts.move_to_provider(userinfo("new", member.email), member) ==
               {:error, :not_admin}
    end

    test "can't take an address somebody else has" do
      insert(:user, email: "lee@example.com")
      admin = insert(:user, sub: "old")

      assert {:error, %Ecto.Changeset{}} =
               Accounts.move_to_provider(userinfo("new", "lee@example.com"), admin)

      assert Repo.reload!(admin).sub == "old"
    end

    test "nobody signed in and no people: is the first administrator" do
      assert {:ok, %User{role: :admin, sub: "new"}} =
               Accounts.move_to_provider(userinfo("new", "kim@example.com"), nil)
    end

    test "nobody signed in: has the account with their verified address" do
      admin = insert(:user, sub: "old", email: "Kim@example.com")

      assert Accounts.move_to_provider(userinfo("new", "kim@example.com"), nil) ==
               {:error, :unknown_person}

      assert {:ok, moved} = Accounts.move_to_provider(verified("new", "kim@example.com"), nil)
      assert moved.id == admin.id
    end

    test "nobody signed in: a member's account does not do" do
      insert(:user, role: :member, email: "kim@example.com")

      assert Accounts.move_to_provider(verified("new", "kim@example.com"), nil) ==
               {:error, :not_admin}
    end

    test "in through break-glass: has the account with their address, or a new one" do
      {:ok, breakglass} = Accounts.get_or_create_breakglass_admin()
      admin = insert(:user, sub: "old", email: "kim@example.com")

      assert {:ok, moved} =
               Accounts.move_to_provider(verified("new", "kim@example.com"), breakglass)

      assert moved.id == admin.id

      assert {:ok, new} =
               Accounts.move_to_provider(userinfo("newer", "lee@example.com"), breakglass)

      assert new.role == :admin
      assert new.id not in [breakglass.id, admin.id]
      assert Repo.reload!(breakglass).sub == "breakglass:breakglass"
    end
  end

  describe "everybody else" do
    setup do
      admin = insert(:user, sub: "old", email: "kim@example.com")
      member = insert(:user, sub: "lee-old", email: "lee@example.com", role: :member)
      {:ok, service} = Accounts.get_or_create_service_account(%{"client_id" => "7"})
      %{admin: admin, member: member, service: service}
    end

    test "keeps their sub when the provider calls people the same", context do
      assert {:ok, _} =
               Accounts.move_to_provider(userinfo("old", "kim@example.com"), context.admin)

      assert Repo.reload!(context.member).sub == "lee-old"
    end

    test "gets their account back by a verified address", %{member: member} = context do
      {:ok, _} = Accounts.move_to_provider(userinfo("new", "kim@example.com"), context.admin)
      assert Repo.reload!(context.service).sub == "service:7"
      assert Repo.reload!(member).sub == "former:#{member.id}:lee-old"

      assert Accounts.get_or_create_from_oidc(userinfo("lee-new", "lee@example.com")) ==
               {:error, :email_not_verified}

      assert {:ok, back} =
               Accounts.get_or_create_from_oidc(verified("lee-new", "LEE@example.com"))

      assert back.id == member.id
      assert back.role == :member
      assert back.sub == "lee-new"
    end

    test "a former sub of one move survives the next", %{member: member} = context do
      {:ok, _} = Accounts.move_to_provider(userinfo("new", "kim@example.com"), context.admin)
      {:ok, _} = Accounts.move_to_provider(userinfo("newer", "kim@example.com"), context.admin)
      assert Repo.reload!(member).sub == "former:#{member.id}:lee-old"
    end

    test "does not where people can change their own address", %{member: member} = context do
      Settings.set("base_domain", "example.com")
      fake = FakeAuthentik.start(permissions: FakeAuthentik.every_right())

      {:ok, _} =
        SignInProvider.link("authentik", %{
          "address" => "https://auth.example.com",
          "token" => FakeAuthentik.token()
        })

      {:ok, _} = SignInProvider.confirm(userinfo("new", "kim@example.com"), context.admin)
      FakeAuthentik.put_settings(fake, %{"default_user_change_email" => true})

      # HIAB's client is told that addresses are verified until the next time HIAB looks.
      assert Accounts.get_or_create_from_oidc(verified("lee-new", "lee@example.com")) ==
               {:error, :email_not_verified}

      FakeAuthentik.put_settings(fake, %{"default_user_change_email" => false})

      assert {:ok, back} =
               Accounts.get_or_create_from_oidc(verified("lee-new", "lee@example.com"))

      assert back.id == member.id
    end
  end
end
