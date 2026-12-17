defmodule HomelabWeb.BreakGlassRedesignTest do
  @moduledoc """
  The break-glass page on the design system: a whole document of its own (no app layout, no
  LiveView) that links the app's stylesheet, applies the stored theme, and draws the
  `auth_page` card with the token form, in its first and its failed state.
  """
  use HomelabWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias HomelabWeb.DaisyClasses

  @token String.duplicate("b", 32)

  setup do
    path = Path.join(System.tmp_dir!(), "bg-redesign-#{System.unique_integer([:positive])}")
    File.write!(path, @token)

    Application.put_env(:homelab, :breakglass, token_file: path, user: "breakglass")
    Application.put_env(:homelab, :breakglass_deny_delay_ms, 0)

    on_exit(fn ->
      Application.delete_env(:homelab, :breakglass)
      Application.delete_env(:homelab, :breakglass_deny_delay_ms)
      File.rm(path)
    end)

    conn =
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)

    {:ok, conn: conn}
  end

  defp document(conn), do: LazyHTML.from_document(conn.resp_body)

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  defp text(doc, selector) do
    doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  defp attr(doc, selector, name), do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  describe "GET" do
    test "is a standalone document on the app's stylesheet and theme", %{conn: conn} do
      conn = get(conn, ~p"/auth/break-glass")

      assert conn.status == 200
      assert ["text/html" <> _] = get_resp_header(conn, "content-type")
      doc = document(conn)

      assert count(doc, "html[lang=en] > head > title") == 1
      assert text(doc, "head > title") == "Break-glass sign in"
      assert attr(doc, "head link[rel=stylesheet]", "href") == [~p"/assets/css/app.css"]

      [theme_script] = doc |> LazyHTML.query("head script") |> Enum.map(&LazyHTML.text/1)
      assert theme_script =~ ~s|localStorage.getItem("phx:theme")|
      assert theme_script =~ ~s|document.documentElement.setAttribute("data-theme", theme)|

      # No app layout and no LiveView: no sidebar, no LiveView root, no app.js.
      assert count(doc, "[data-phx-main], [data-phx-session], #app-sidebar, script[src]") == 0
      assert DaisyClasses.find(conn.resp_body) == []
    end

    test "has no inline stylesheet and no hex colours", %{conn: conn} do
      conn = get(conn, ~p"/auth/break-glass")
      doc = document(conn)

      assert count(doc, "style") == 0

      for style <- attr(doc, "[style]", "style") do
        refute style =~ ~r/#[0-9a-fA-F]{3,8}\b/, "hex colour in style=#{inspect(style)}"
      end
    end

    test "draws the auth card with the brand, the title and the token form", %{conn: conn} do
      conn = get(conn, ~p"/auth/break-glass")
      doc = document(conn)

      assert text(doc, "#break-glass.hl-auth .hl-auth-brand") == "Homelab-in-a-box"
      assert count(doc, "#break-glass .hl-auth-brand .hl-subtle") == 0
      assert count(doc, "#break-glass section.hl-card.hl-auth-card > .hl-auth-body") == 1
      assert text(doc, "#break-glass-title") == "Break-glass sign in"

      assert text(doc, ".hl-auth-title p") == "Emergency access for when OIDC is unavailable."

      form = "#break-glass .hl-auth-card .hl-auth-body form#break-glass-form"
      assert attr(doc, form, "method") == ["post"]
      assert attr(doc, form, "action") == ["/auth/break-glass"]

      [csrf] = attr(doc, "#{form} input[type=hidden][name=_csrf_token]", "value")
      assert csrf != ""

      token = "#{form} label.hl-field input#token.hl-input"
      assert text(doc, "#{form} label.hl-field") == "Break-glass token"
      assert attr(doc, token, "name") == ["token"]
      assert attr(doc, token, "type") == ["password"]
      assert attr(doc, token, "autocomplete") == ["off"]
      assert count(doc, "#{token}[autofocus][required]") == 1

      assert text(doc, "#{form} button#break-glass-submit.hl-btn-primary[type=submit]") ==
               "Sign in"

      assert text(doc, "#break-glass-warning.hl-notice.hl-warning[role=note]") ==
               "This bypasses your identity provider. Every use is audited. Rotate the token after use."

      assert count(doc, "#break-glass-error") == 0
    end
  end

  describe "a failed sign-in" do
    test "answers 401 with the error above the form", %{conn: conn} do
      {conn, log} =
        with_log(fn ->
          post(conn, ~p"/auth/break-glass", %{"token" => "wrong-but-long-enough-token-xxx"})
        end)

      assert log =~ "BREAK-GLASS login DENIED"
      assert conn.status == 401
      doc = document(conn)

      assert text(
               doc,
               "#break-glass .hl-auth-body #break-glass-error.hl-notice.hl-error[role=alert]"
             ) ==
               "Invalid break-glass token."

      assert count(doc, "#break-glass-form input#token") == 1
      assert DaisyClasses.find(conn.resp_body) == []
    end
  end
end
