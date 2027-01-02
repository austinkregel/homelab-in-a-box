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

  # To a provider with another issuer than the one before.
  defp move(userinfo, user), do: Accounts.move_to_provider(userinfo, user, false)

  describe "the person who moves it" do
    test "signed in, keeps their account whatever address they have there" do
      admin = insert(:user, sub: "old", email: "kim@example.com")

      assert {:ok, moved} = move(userinfo("new", "kim@example.org"), admin)

      assert moved.id == admin.id
      assert %User{sub: "new", email: "kim@example.org", role: :admin} = Repo.reload!(admin)
    end

    test "can't be a member" do
      member = insert(:user, role: :member)
      assert move(userinfo("new", member.email), member) == {:error, :not_admin}
    end

    test "can't take an address somebody else has" do
      insert(:user, email: "lee@example.com")
      admin = insert(:user, sub: "old")

      assert {:error, %Ecto.Changeset{}} = move(userinfo("new", "lee@example.com"), admin)
      assert Repo.reload!(admin).sub == "old"
    end

    test "keeps the account they are signed in to when their new ID was somebody else's" do
      kim = insert(:user, sub: "1", email: "kim@example.com")
      lee = insert(:user, sub: "2", email: "lee@example.com")

      assert {:ok, moved} = move(verified("2", "kim@example.com"), kim)
      assert moved.id == kim.id
      assert %User{email: "kim@example.com", sub: "2"} = Repo.reload!(kim)
      assert %User{email: "lee@example.com", sub: "former:" <> _} = Repo.reload!(lee)
    end

    test "moves it also when somebody else has an ID as long as one can be" do
      kim = insert(:user, sub: "old", email: "kim@example.com")
      lee = insert(:user, sub: String.duplicate("é", 255), email: "lee@example.com")

      assert {:ok, %User{sub: "new"}} = move(userinfo("new", "kim@example.com"), kim)
      assert %User{sub: "former:" <> _ = former} = Repo.reload!(lee)
      assert String.length(former) == 255

      # Who gets it back by their address.
      assert {:ok, back} = Accounts.get_or_create_from_oidc(verified("lee", "lee@example.com"))
      assert back.id == lee.id
    end

    test "at the same issuer, can't be somebody else who has an account" do
      kim = insert(:user, sub: "1", email: "kim@example.com")
      lee = insert(:user, sub: "2", email: "lee@example.com")

      assert Accounts.move_to_provider(verified("2", "lee@example.com"), kim, true) ==
               {:error, :another_account}

      assert Repo.reload!(kim).sub == "1"
      assert Repo.reload!(lee).sub == "2"
    end

    test "nobody signed in and no people: is the first administrator" do
      assert {:ok, %User{role: :admin, sub: "new"}} =
               move(userinfo("new", "kim@example.com"), nil)
    end

    test "nobody signed in and no people: has to be on the list of addresses, if there is one" do
      Settings.set("oidc_allowed_emails", "@example.com")
      assert move(userinfo("new", "kim@example.net"), nil) == {:error, :not_allowed}
      assert Repo.aggregate(User, :count) == 0
      assert {:ok, %User{role: :admin}} = move(userinfo("new", "kim@example.com"), nil)
    end

    test "nobody signed in gets nobody's account, whatever the address" do
      admin = insert(:user, sub: "old", email: "kim@example.com")
      assert move(verified("new", "kim@example.com"), nil) == {:error, :unknown_person}
      assert Repo.reload!(admin).sub == "old"
    end

    test "in through break-glass: has the account with their address, or a new one" do
      {:ok, breakglass} = Accounts.get_or_create_breakglass_admin()
      admin = insert(:user, sub: "old", email: "kim@example.com")

      assert {:ok, moved} = move(verified("new", "kim@example.com"), breakglass)
      assert moved.id == admin.id

      assert {:ok, new} = move(userinfo("newer", "lee@example.com"), breakglass)
      assert new.role == :admin
      assert new.id not in [breakglass.id, admin.id]
      assert Repo.reload!(breakglass).sub == "breakglass:breakglass"
    end

    test "in through break-glass: a member's account does not do" do
      {:ok, breakglass} = Accounts.get_or_create_breakglass_admin()
      insert(:user, role: :member, email: "kim@example.com")
      assert move(verified("new", "kim@example.com"), breakglass) == {:error, :not_admin}
    end
  end

  describe "an ID like those HIAB makes up" do
    for sub <- ["breakglass:breakglass", "service:7", "former:1:kim"] do
      test "signs nobody in: #{sub}" do
        {:ok, _} = Accounts.get_or_create_breakglass_admin()
        {:ok, _} = Accounts.get_or_create_service_account(%{"client_id" => "7"})
        kim = insert(:user, sub: "old", email: "kim@example.com")
        before = Repo.all(User)

        assert Accounts.get_or_create_from_oidc(verified(unquote(sub), "kim@example.com")) ==
                 {:error, :reserved_sub}

        assert move(verified(unquote(sub), "kim@example.com"), kim) == {:error, :reserved_sub}
        assert Repo.all(User) == before
      end
    end
  end

  describe "everybody else" do
    setup do
      admin = insert(:user, sub: "old", email: "kim@example.com")
      member = insert(:user, sub: "lee-old", email: "lee@example.com", role: :member)
      {:ok, service} = Accounts.get_or_create_service_account(%{"client_id" => "7"})
      %{admin: admin, member: member, service: service}
    end

    test "keeps their ID at the same issuer", context do
      assert {:ok, _} =
               Accounts.move_to_provider(userinfo("old", "kim@example.com"), context.admin, true)

      assert Repo.reload!(context.member).sub == "lee-old"
    end

    test "does not at another one, even when it calls the mover the same", context do
      assert {:ok, _} = move(userinfo("old", "kim@example.com"), context.admin)
      assert Repo.reload!(context.member).sub == "former:#{context.member.id}:lee-old"

      # Whoever the new provider calls that is somebody else.
      assert Accounts.get_or_create_from_oidc(userinfo("lee-old", "max@example.net")) ==
               {:error, :not_allowed}
    end

    test "gets their account back by a verified address", %{member: member} = context do
      {:ok, _} = move(userinfo("new", "kim@example.com"), context.admin)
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

    test "of two accounts that differ in capitals, gets the one written alike", context do
      capital = insert(:user, sub: "lee-2", email: "Lee@example.com", role: :member)
      {:ok, _} = move(userinfo("new", "kim@example.com"), context.admin)

      assert Accounts.get_or_create_from_oidc(verified("n", "LEE@example.com")) ==
               {:error, :several_accounts}

      assert {:ok, %User{id: id}} =
               Accounts.get_or_create_from_oidc(verified("n", "Lee@example.com"))

      assert id == capital.id
    end

    test "a former sub of one move survives the next", %{member: member} = context do
      {:ok, _} = move(userinfo("new", "kim@example.com"), context.admin)
      {:ok, _} = move(userinfo("newer", "kim@example.com"), context.admin)
      assert Repo.reload!(member).sub == "former:#{member.id}:lee-old"
    end

    test "does not where people can change their own address", %{member: member} = context do
      Settings.set("base_domain", "example.com")
      fake = FakeAuthentik.start(permissions: FakeAuthentik.every_right())

      {:ok, %{"client" => client}} =
        SignInProvider.link("authentik", %{
          "address" => "https://auth.example.com",
          "token" => FakeAuthentik.token()
        })

      {:ok, _} = SignInProvider.confirm(userinfo("new", "kim@example.com"), context.admin, client)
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
