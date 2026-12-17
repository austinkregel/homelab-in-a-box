defmodule HomelabWeb.BreakGlassHTML do
  @moduledoc """
  The break-glass sign-in page (`HomelabWeb.BreakGlassController`).

  `page/1` is a whole document rather than content for the app's layouts: it renders from its
  own two assigns only, so it works when the session and the rest of the app cannot be relied
  on. It links the app's stylesheet and applies the stored theme the way the root layout does.
  """
  use HomelabWeb, :html

  @doc """
  The token form, with `error` above it when a sign-in failed.

  Called directly rather than from HEEx, so every assign is passed: `error` is nil when there
  is nothing to report.
  """
  attr :csrf_token, :string, required: true
  attr :error, :string, required: true, doc: "what went wrong, or nil"

  def page(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>Break-glass sign in</title>
        <link rel="stylesheet" href={~p"/assets/css/app.css"} />
        <script>
          (() => {
            const setTheme = (theme) => {
              if (theme === "system") {
                localStorage.removeItem("phx:theme");
                document.documentElement.removeAttribute("data-theme");
              } else {
                localStorage.setItem("phx:theme", theme);
                document.documentElement.setAttribute("data-theme", theme);
              }
            };
            if (!document.documentElement.hasAttribute("data-theme")) {
              setTheme(localStorage.getItem("phx:theme") || "system");
            }
            window.addEventListener("storage", (e) => e.key === "phx:theme" && setTheme(e.newValue || "system"));

            window.addEventListener("phx:set-theme", (e) => setTheme(e.target.dataset.phxTheme));
          })();
        </script>
      </head>
      <body>
        <.auth_page id="break-glass" variant="card">
          <:title subtitle="Emergency access for when OIDC is unavailable.">
            Break-glass sign in
          </:title>
          <div :if={@error} id="break-glass-error" class="hl-notice hl-error" role="alert">
            <.icon name="hero-exclamation-triangle" class="hl-icon size-4" />
            <div><strong>{@error}</strong></div>
          </div>
          <form
            id="break-glass-form"
            method="post"
            action={~p"/auth/break-glass"}
            class="flex flex-col gap-4"
          >
            <input type="hidden" name="_csrf_token" value={@csrf_token} />
            <label class="hl-field">
              Break-glass token
              <input
                id="token"
                name="token"
                type="password"
                class="hl-input hl-mono"
                autocomplete="off"
                autofocus
                required
              />
            </label>
            <button
              id="break-glass-submit"
              type="submit"
              class="hl-btn hl-btn-primary hl-btn-lifted justify-center"
            >
              Sign in
            </button>
          </form>
          <div id="break-glass-warning" class="hl-notice hl-warning" role="note">
            <.icon name="hero-lock-closed" class="hl-icon size-4" />
            <div>
              <p>
                This bypasses your identity provider. Every use is audited. Rotate the token after use.
              </p>
            </div>
          </div>
        </.auth_page>
      </body>
    </html>
    """
  end
end
