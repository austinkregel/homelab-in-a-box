defmodule HomelabWeb.SettingsLive.UsersSection do
  @moduledoc """
  The Users section of Settings: every account, people and service accounts alike, with
  the role select for each person.
  """
  use HomelabWeb, :html

  alias Homelab.Accounts

  attr :users, :list, required: true

  def section(assigns) do
    services = Enum.count(assigns.users, &Accounts.service?/1)

    assigns =
      assign(assigns, :summary, summary(length(assigns.users) - services, services))

    ~H"""
    <div class="hl-settings">
      <.settings_group id="users" title="Users" description={if(@users != [], do: @summary)}>
        <.empty_state
          :if={@users == []}
          id="users-empty"
          icon="hero-users"
          title="No users yet"
        >
          Users are created when they sign in via OIDC.
        </.empty_state>

        <.table_well :if={@users != []} id="users-rows" rows={@users} row_id={&"user-#{&1.id}"}>
          <:col :let={user} label="Email">
            <span class={["hl-row flex-nowrap", Accounts.service?(user) && "opacity-55"]}>
              <span>{user.email}</span>
              <span :if={Accounts.service?(user)} class="hl-tag">Service</span>
            </span>
          </:col>
          <:col :let={user} label="Name">
            <span class={Accounts.service?(user) && "opacity-55"}>{user.name || "—"}</span>
          </:col>
          <:col :let={user} label="Role">
            <%!-- `disabled` is an affordance; `Accounts.update_user/2` is the defence. --%>
            <form
              id={"user-role-form-#{user.id}"}
              phx-change="update_user_role"
              class={Accounts.service?(user) && "opacity-55"}
            >
              <input type="hidden" name="user_id" value={user.id} />
              <select
                id={"user-role-#{user.id}"}
                name="role"
                disabled={Accounts.service?(user)}
                aria-label={"Role for #{user.email}"}
                title={
                  Accounts.service?(user) &&
                    "Granted by the issuer; change the client's scopes there"
                }
                class="hl-input h-8 w-32 text-[13px]"
              >
                <option :if={Accounts.service?(user)} value="service" selected>Service</option>
                <option
                  :if={not Accounts.service?(user)}
                  value="admin"
                  selected={user.role == :admin}
                >
                  Admin
                </option>
                <option
                  :if={not Accounts.service?(user)}
                  value="member"
                  selected={user.role == :member}
                >
                  Member
                </option>
              </select>
            </form>
          </:col>
          <:col :let={user} label="Last login">
            <span class={Accounts.service?(user) && "opacity-55"}>
              {(user.last_login_at && Calendar.strftime(user.last_login_at, "%b %d, %Y %H:%M")) ||
                "—"}
            </span>
          </:col>
        </.table_well>
      </.settings_group>
    </div>
    """
  end

  defp summary(people, 0), do: count(people, "user")
  defp summary(people, services), do: "#{count(people, "user")} · #{count(services, "service")}"

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"
end
