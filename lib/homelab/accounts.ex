defmodule Homelab.Accounts do
  @moduledoc """
  Context for user accounts.
  """
  require Logger

  alias Homelab.Repo
  alias Homelab.Accounts.User
  alias Homelab.Settings
  alias Homelab.SignInProvider

  @breakglass_sub_prefix "breakglass:"
  @former_sub_prefix "former:"
  @service_sub_prefix "service:"
  @own_sub_prefixes [@breakglass_sub_prefix, @former_sub_prefix, @service_sub_prefix]

  @doc """
  Gets a single user by id.
  """
  def get_user(id) when is_integer(id) do
    Repo.get(User, id)
  end

  def get_user(_), do: nil

  @doc """
  Gets a user by OIDC subject (sub) claim.
  """
  def get_user_by_sub(sub) when is_binary(sub) do
    Repo.get_by(User, sub: sub)
  end

  def get_user_by_sub(_), do: nil

  @doc """
  Gets or creates a user from OIDC userinfo.

  Expects a map with "sub", "email", "name", and optionally "picture" keys.
  Upserts based on the sub claim.

  A `sub` this instance has seen before always signs in — the gate below is about
  PROVISIONING, not authentication, and an existing user's role is never changed by
  signing in again.

  An unknown `sub` is only provisioned when one of these says yes:

    * **they are the first person to sign in.** Somebody has to be able to get in, and
      they become the `:admin` — otherwise a fresh install is born with no administrator
      and no way to appoint one. The break-glass admin and service accounts are not
      people and do not count: break-glass is a way into an install before the issuer
      works, and whoever used it is the person about to sign in. When
      `oidc_allowed_emails` is set, the first person has to be on it too.
    * **`oidc_allowed_emails` matches.** Comma- or newline-separated; an entry is either
      a full address or a domain written `@example.com`. Case-insensitive. A domain entry
      matches the address's domain exactly, never as a suffix, so `@example.com` does not
      admit `evil@example.com.attacker.net`.
    * **`oidc_auto_provision` is `"true"`.** The old behaviour, kept as an explicit
      opt-in for anyone whose issuer is already the access boundary (a private IdP that
      only holds the accounts it should).

  Otherwise `{:error, :not_allowed}`. This matters because the issuer is frequently NOT
  an access boundary: a public Google or GitHub OIDC app will mint a token for anyone
  alive, and every such account used to land here with full control of the Docker host.

  Somebody with an account from before HIAB's sign-in moved gets it back by its address, or
  `{:error, :email_not_verified}`, or `{:error, :several_accounts}` when more than one has
  it in other letters. A `sub` like those HIAB makes up itself is refused with
  `{:error, :reserved_sub}`.
  """
  def get_or_create_from_oidc(attrs) when is_map(attrs) do
    sub = Map.get(attrs, "sub") || Map.get(attrs, :sub)
    email = Map.get(attrs, "email") || Map.get(attrs, :email)
    name = Map.get(attrs, "name") || Map.get(attrs, :name)
    picture = Map.get(attrs, "picture") || Map.get(attrs, :picture)

    oidc_attrs = %{
      sub: sub,
      email: email,
      name: name,
      avatar_url: picture
    }

    with :ok <- issued_sub(sub) do
      case get_user_by_sub(sub) || from_before(email) do
        nil -> provision_from_oidc(oidc_attrs)
        %User{} = user -> update_from_oidc(user, oidc_attrs, verified_email?(attrs))
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Only HIAB names an account like this, and a provider that did would sign somebody in as
  # the break-glass admin, a machine, or a person from before a move.
  defp issued_sub(sub) do
    if is_binary(sub) and String.starts_with?(sub, @own_sub_prefixes),
      do: {:error, :reserved_sub},
      else: :ok
  end

  defp update_from_oidc(%User{sub: @former_sub_prefix <> _} = user, attrs, verified?) do
    if verified? and SignInProvider.vouches_for_emails?(),
      do: user |> User.changeset(attrs) |> Repo.update(),
      else: {:error, :email_not_verified}
  end

  defp update_from_oidc(user, attrs, _verified?),
    do: user |> User.changeset(attrs) |> Repo.update()

  defp verified_email?(userinfo),
    do: (Map.get(userinfo, "email_verified") || Map.get(userinfo, :email_verified)) == true

  # The account somebody had before HIAB's sign-in moved to another provider.
  defp from_before(email) when is_binary(email) do
    import Ecto.Query
    with_email(from(u in people(), where: like(u.sub, ^"#{@former_sub_prefix}%")), email)
  end

  defp from_before(_email), do: nil

  # Addresses are unique letter for letter, so several accounts can differ in case only. The
  # one that is written the same is theirs then, and without it nobody can tell.
  defp with_email(people, email) do
    import Ecto.Query
    email = String.trim(email)

    case Repo.all(from u in people, where: fragment("lower(?) = lower(?)", u.email, ^email)) do
      [] -> nil
      [user] -> user
      several -> Enum.find(several, {:error, :several_accounts}, &(&1.email == email))
    end
  end

  @doc """
  Makes the person `userinfo` is about the administrator who moves HIAB's sign-in to another
  provider, and returns their account. `user` is who is signed in to HIAB, or nil while it
  has no people.

  A `sub` counts only at the issuer it came from. `same_issuer?` says whether the provider
  has the issuer HIAB signs people in at now: then everybody else keeps theirs. Otherwise
  they keep their account with a `sub` nobody has, and get it back the first time they sign
  in with the same address, if it is verified (`get_or_create_from_oidc/1`).

  The account is the one of the person signed in to HIAB. Somebody in through break-glass is
  not signed in as a person, and gets the first of these there is:

    * the account with the `sub`, at the same issuer;
    * the one with the email address, if that is verified;
    * a new one, as the first person gets when nobody is signed in.

  Refused with:

    * `:not_admin` - they would be the only one who can sign in, and are no administrator
    * `:another_account` - they signed in there as somebody else who has an account here
    * `:unknown_person` - nobody is signed in to HIAB, which has people
    * `:not_allowed` - a new account that `oidc_allowed_emails` has not
    * `:several_accounts` and `:reserved_sub` - as in `get_or_create_from_oidc/1`
  """
  @spec move_to_provider(map(), User.t() | nil, boolean()) ::
          {:ok, User.t()}
          | {:error,
             :not_admin
             | :another_account
             | :unknown_person
             | :not_allowed
             | :several_accounts
             | :reserved_sub
             | Ecto.Changeset.t()}
  def move_to_provider(%{"sub" => sub} = userinfo, user, same_issuer?) do
    attrs = %{
      sub: sub,
      email: userinfo["email"],
      name: userinfo["name"],
      avatar_url: userinfo["picture"]
    }

    Repo.transact(fn ->
      known = if same_issuer?, do: get_user_by_sub(sub)

      with :ok <- issued_sub(sub),
           {:ok, mover} <- mover(userinfo, user, known),
           :ok <- set_subs_aside(mover, same_issuer?),
           do: mover |> User.changeset(attrs) |> Repo.insert_or_update()
    end)
  end

  defp set_subs_aside(_mover, true = _same_issuer?), do: :ok

  # Before the mover gets theirs, which somebody else may have at the issuer before. The id of
  # the account is what makes it nobody's, so a long one may lose its end.
  defp set_subs_aside(mover, false = _same_issuer?) do
    import Ecto.Query

    Repo.update_all(
      from(u in people(),
        where: u.id != ^(mover.id || 0) and not like(u.sub, ^"#{@former_sub_prefix}%"),
        update: [
          set: [
            sub:
              fragment(
                "left(? || ? || ':' || ?, ?)",
                ^@former_sub_prefix,
                u.id,
                u.sub,
                ^User.longest()
              )
          ]
        ]
      ),
      []
    )

    :ok
  end

  defp mover(userinfo, nil, _known),
    do: if(first_person?(), do: new_admin(userinfo), else: {:error, :unknown_person})

  defp mover(userinfo, user, known) do
    cond do
      not admin?(user) -> {:error, :not_admin}
      not person?(user) -> known_admin(known || person_with_email(userinfo), userinfo)
      is_nil(known) or known.id == user.id -> {:ok, user}
      true -> {:error, :another_account}
    end
  end

  defp known_admin(nil, userinfo), do: new_admin(userinfo)
  defp known_admin(%User{role: :admin} = user, _userinfo), do: {:ok, user}
  defp known_admin(%User{}, _userinfo), do: {:error, :not_admin}
  defp known_admin({:error, reason}, _userinfo), do: {:error, reason}

  defp new_admin(userinfo) do
    if allowed_emails() == [] or email_allowed?(userinfo["email"]),
      do: {:ok, %User{role: :admin}},
      else: {:error, :not_allowed}
  end

  defp person_with_email(%{"email" => email} = userinfo) when is_binary(email),
    do: if(verified_email?(userinfo), do: with_email(people(), email))

  defp person_with_email(_userinfo), do: nil

  defp person?(%User{id: id}) do
    import Ecto.Query
    Repo.exists?(from u in people(), where: u.id == ^id)
  end

  # Everybody but service accounts and the break-glass admin.
  defp people do
    import Ecto.Query
    from u in User, where: u.role != :service and not like(u.sub, ^"#{@breakglass_sub_prefix}%")
  end

  defp provision_from_oidc(oidc_attrs) do
    cond do
      first_person?() and (allowed_emails() == [] or email_allowed?(oidc_attrs.email)) ->
        %User{}
        |> User.changeset(Map.put(oidc_attrs, :role, :admin))
        |> Repo.insert()

      provisioning_allowed?(oidc_attrs.email) ->
        %User{}
        |> User.changeset(Map.put(oidc_attrs, :role, :member))
        |> Repo.insert()

      true ->
        Logger.warning(
          "OIDC provisioning refused for sub=#{inspect(oidc_attrs.sub)} " <>
            "email=#{inspect(oidc_attrs.email)}: not on oidc_allowed_emails and " <>
            "oidc_auto_provision is not enabled."
        )

        {:error, :not_allowed}
    end
  end

  defp first_person?, do: not Repo.exists?(people())

  defp provisioning_allowed?(email) do
    Settings.get("oidc_auto_provision") == "true" or email_allowed?(email)
  end

  defp email_allowed?(email) when is_binary(email) do
    email = String.downcase(String.trim(email))
    domain = email |> String.split("@") |> List.last()

    Enum.any?(allowed_emails(), fn
      "@" <> allowed_domain -> allowed_domain == domain
      allowed_email -> allowed_email == email
    end)
  end

  defp email_allowed?(_), do: false

  defp allowed_emails do
    "oidc_allowed_emails"
    |> Settings.get("")
    |> to_string()
    |> String.split([",", "\n"], trim: true)
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  Gets or creates the local break-glass admin user.

  This is the identity a successful `Homelab.Auth.BreakGlass` login assumes. It
  is a real `:admin` row, keyed on a synthetic `sub` so it never collides with an
  OIDC-provisioned user. The `label` only affects the synthetic sub/email, so the
  same operator always maps to the same row across break-glass logins.
  """
  def get_or_create_breakglass_admin(label \\ "breakglass") when is_binary(label) do
    sub = @breakglass_sub_prefix <> label

    case get_user_by_sub(sub) do
      nil ->
        %User{}
        |> User.changeset(%{
          sub: sub,
          email: "#{label}@breakglass.local",
          name: "Break-glass Admin",
          role: :admin
        })
        |> Repo.insert()

      user ->
        {:ok, user}
    end
  end

  @doc """
  Gets or creates the row standing in for a machine principal.

  `attrs` is the issuer's machine-info body (`client_id`, `name`, `scopes`). The row
  exists so the audit trail has something to name, and it is the machine's own row so an
  agent's writes never carry an operator's name.

  Deliberately not `get_or_create_from_oidc/1`: that one makes the first `sub` to arrive
  an `:admin`, which on a fresh box would hand the Docker host to whichever agent
  authenticated first. Scopes are ignored — they live in the issuer.
  """
  def get_or_create_service_account(attrs) when is_map(attrs) do
    case client_id(attrs) do
      nil ->
        {:error, :missing_client_id}

      client_id ->
        sub = @service_sub_prefix <> client_id

        case get_user_by_sub(sub) do
          nil ->
            %User{}
            |> User.changeset(%{
              sub: sub,
              email: "#{client_id}@service.local",
              name: service_name(attrs, client_id),
              role: :service
            })
            |> Repo.insert()

          user ->
            {:ok, user}
        end
    end
  end

  # An issuer may send a number; "7" and 7 must not become two rows for one credential.
  defp client_id(attrs) do
    case Map.get(attrs, "client_id") || Map.get(attrs, :client_id) do
      id when is_binary(id) -> if String.trim(id) == "", do: nil, else: String.trim(id)
      id when is_integer(id) -> Integer.to_string(id)
      _ -> nil
    end
  end

  # The only human-readable handle for an agent in the activity log, and often unset.
  defp service_name(attrs, client_id) do
    case Map.get(attrs, "name") || Map.get(attrs, :name) do
      name when is_binary(name) ->
        if String.trim(name) == "", do: "Service #{client_id}", else: String.trim(name)

      _ ->
        "Service #{client_id}"
    end
  end

  @doc """
  Lists every principal, people and machines alike.

  Service accounts sort last rather than being hidden — a machine credential nobody can
  see is one nobody thinks to revoke. Ties break on `id` so renders are stable.
  """
  def list_users do
    import Ecto.Query

    Repo.all(
      from u in User,
        order_by: [
          asc: fragment("CASE WHEN ? = 'service' THEN 1 ELSE 0 END", u.role),
          asc: u.id
        ]
    )
  end

  @doc """
  Lists all admin users (recipients for system alerts).
  """
  def list_admins do
    import Ecto.Query
    Repo.all(from u in User, where: u.role == :admin)
  end

  @doc """
  Whether this user is an administrator.

  Public, and takes the user rather than a conn or a socket, so the plug, the LiveView
  `on_mount` hook, and any view that needs to hide or refuse a privileged control all
  answer the question the same way instead of growing separate, drifting definitions.
  `nil` (nobody signed in) is not an administrator.
  """
  @spec admin?(User.t() | nil) :: boolean()
  def admin?(%User{role: :admin}), do: true
  def admin?(_), do: false

  @doc """
  Whether this user may set HIAB up: anybody while it has no administrator, and from then on
  an administrator, the break-glass one included.
  """
  @spec may_set_up?(User.t() | nil) :: boolean()
  def may_set_up?(user) do
    import Ecto.Query
    admin?(user) or not Repo.exists?(from u in User, where: u.role == :admin)
  end

  @doc "Whether this principal is a machine rather than a person."
  @spec service?(User.t() | nil) :: boolean()
  def service?(%User{role: :service}), do: true
  def service?(_), do: false

  @doc """
  Whether this user is the only administrator left.

  Public so a caller can refuse before it tries, and say why — `update_user/2` returns
  an ordinary changeset error, which reads as "invalid" rather than "not allowed".
  """
  @spec last_admin?(User.t() | nil) :: boolean()
  def last_admin?(%User{role: :admin, id: id}) do
    import Ecto.Query

    Repo.one(from u in User, where: u.role == :admin, select: count()) == 1 and
      Repo.exists?(from u in User, where: u.role == :admin and u.id == ^id)
  end

  def last_admin?(_), do: false

  @doc """
  Updates a user.

  Refuses to demote the last administrator, and refuses to move any row into or out of
  `:service`. Both come back as an error on `:role`.

  That refusal lives here rather than at the one LiveView that calls it today because it
  is an invariant of the account model, and nothing else defends it: there is no delete
  or deactivate to route around, and demoting the last administrator would leave the
  instance with no way to reach Settings at all — recoverable only from a break-glass
  token. The API and anything written later need the same answer.
  """
  def update_user(%User{} = user, attrs) do
    user
    |> User.changeset(attrs)
    |> refuse_last_admin_demotion(user)
    |> refuse_service_role_change(user)
    |> Repo.update()
  end

  # `:service` is a kind, not a rung: promoting one breaches the admin ceiling, demoting it
  # reclassifies a robot as a person. Reachable via `String.to_existing_atom/1` on form input.
  defp refuse_service_role_change(changeset, user) do
    new_role = Ecto.Changeset.get_field(changeset, :role)

    cond do
      user.role == :service and new_role != :service ->
        Ecto.Changeset.add_error(
          changeset,
          :role,
          "cannot be changed: a service account's privileges come from its token, not its role"
        )

      user.role != :service and new_role == :service ->
        Ecto.Changeset.add_error(
          changeset,
          :role,
          "cannot be set: service accounts are created from a machine token, not by promotion"
        )

      true ->
        changeset
    end
  end

  defp refuse_last_admin_demotion(changeset, user) do
    demoting? =
      user.role == :admin and Ecto.Changeset.get_field(changeset, :role) != :admin

    if demoting? and last_admin?(user) do
      Ecto.Changeset.add_error(
        changeset,
        :role,
        "cannot be changed: this is the only administrator left"
      )
    else
      changeset
    end
  end

  @doc """
  Updates the last login timestamp for a user.
  """
  def update_last_login(%User{} = user) do
    user
    |> Ecto.Changeset.change(%{last_login_at: DateTime.utc_now() |> DateTime.truncate(:second)})
    |> Repo.update()
  end
end
