defmodule HomelabWeb.UnsetInstanceNameTest do
  @moduledoc """
  An install that never named itself (no HOMELAB_INSTANCE_NAME, nothing saved in the
  wizard) shows its instance name as blank, in Settings and in the setup wizard.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Homelab.Settings

  setup do
    Settings.reset_cache()
    on_exit(&Settings.reset_cache/0)
    assert Settings.get("instance_name") == nil
    :ok
  end

  defp value_of(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("value")
  end

  test "Settings › General shows it blank", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings?section=general")

    assert has_element?(view, "#general-instance-name")
    assert value_of(view, "#general-instance-name") in [[], [""]]
  end

  test "the setup wizard's first step shows it blank" do
    {:ok, _} = Settings.set("setup_completed", "false")
    {:ok, view, _html} = live(Phoenix.ConnTest.build_conn(), ~p"/setup?step=1")

    assert has_element?(view, "#step1_instance_name")
    assert value_of(view, "#step1_instance_name") in [[], [""]]
  end
end
