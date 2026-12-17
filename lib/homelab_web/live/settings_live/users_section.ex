defmodule HomelabWeb.SettingsLive.UsersSection do
  @moduledoc """
  The Users section of Settings: every account, people and service accounts alike, with
  the role select for each person.
  """
  use HomelabWeb, :html

  alias Homelab.Accounts

  attr :users, :list, required: true

  def section(assigns) do
    ~H"""
    <div class="p-4">
      <h2 class="text-lg font-semibold text-base-content mb-4">Users</h2>
      <div :if={@users == []} class="py-8 text-center text-sm text-base-content/50">
        No users yet. Users are created when they sign in via OIDC.
      </div>
      <div :if={@users != []}>
        <table class="w-full">
          <thead>
            <tr class="border-b border-base-content/[0.06]">
              <th class="text-left text-[11px] font-semibold uppercase tracking-wider text-base-content/35 px-4 py-3">
                Email
              </th>
              <th class="text-left text-[11px] font-semibold uppercase tracking-wider text-base-content/35 px-4 py-3">
                Name
              </th>
              <th class="text-left text-[11px] font-semibold uppercase tracking-wider text-base-content/35 px-4 py-3">
                Role
              </th>
              <th class="text-left text-[11px] font-semibold uppercase tracking-wider text-base-content/35 px-4 py-3">
                Last Login
              </th>
            </tr>
          </thead>
          <tbody class="divide-y divide-base-content/[0.04]">
            <tr
              :for={user <- @users}
              class={["hover:bg-base-content/[0.02]", Accounts.service?(user) && "opacity-55"]}
            >
              <td class="px-4 py-3 text-sm text-base-content">
                <div class="flex items-center gap-2">
                  <span>{user.email}</span>
                  <span
                    :if={Accounts.service?(user)}
                    class="rounded px-1.5 py-0.5 text-[10px] font-medium uppercase tracking-wide bg-base-content/[0.06] text-base-content/50"
                  >
                    Service
                  </span>
                </div>
              </td>
              <td class="px-4 py-3 text-sm text-base-content/70">{user.name || "—"}</td>
              <td class="px-4 py-3">
                <%!-- `disabled` is an affordance; `Accounts.update_user/2` is the defence. --%>
                <form phx-change="update_user_role" class="inline">
                  <input type="hidden" name="user_id" value={user.id} />
                  <select
                    name="role"
                    disabled={Accounts.service?(user)}
                    title={
                      Accounts.service?(user) &&
                        "Granted by the issuer; change the client's scopes there"
                    }
                    class={[
                      "rounded-lg bg-base-200 border-0 text-sm py-1.5 px-2",
                      if(Accounts.service?(user),
                        do: "text-base-content/40 cursor-not-allowed",
                        else: "text-base-content cursor-pointer"
                      )
                    ]}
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
              </td>
              <td class="px-4 py-3 text-sm text-base-content/50">
                {(user.last_login_at && Calendar.strftime(user.last_login_at, "%b %d, %Y %H:%M")) ||
                  "—"}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end
end
