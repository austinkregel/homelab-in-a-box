defmodule HomelabWeb.WorkbenchUploadErrorsTest do
  @moduledoc """
  A file the Workbench upload refuses is named on the page with the reason, and can be
  dismissed.
  """
  use HomelabWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Homelab.Factory

  setup do
    insert(:tenant)

    workbench = Application.get_env(:homelab, :workbench)

    root =
      Path.join(
        System.tmp_dir!(),
        "workbench-upload-errors-#{System.unique_integer([:positive])}"
      )

    # The upload's size limit is the workspace quota, read when the page mounts.
    Application.put_env(
      :homelab,
      :workbench,
      workbench |> Keyword.put(:root, root) |> Keyword.put(:quota_bytes, 16)
    )

    on_exit(fn ->
      Application.put_env(:homelab, :workbench, workbench)
      File.rm_rf(root)
    end)

    :ok
  end

  test "a file larger than the workspace quota is named with the reason", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/workbench")

    upload =
      file_input(view, "#upload-form", :context_files, [
        %{name: "big.bin", content: String.duplicate("x", 64), type: "application/octet-stream"}
      ])

    _ = preflight_upload(upload)

    assert has_element?(view, "#upload-entry-errors [data-upload-entry='big.bin']", "big.bin")

    assert has_element?(
             view,
             "#upload-entry-errors [data-upload-entry='big.bin']",
             "exceeds the workspace quota"
           )

    refute has_element?(view, "#workspace-files")
  end

  test "dismissing the refused file clears its message", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/workbench")

    upload =
      file_input(view, "#upload-form", :context_files, [
        %{name: "big.bin", content: String.duplicate("x", 64), type: "application/octet-stream"}
      ])

    _ = preflight_upload(upload)

    view
    |> element("#upload-entry-errors [data-upload-entry='big.bin'] button")
    |> render_click()

    refute has_element?(view, "#upload-entry-errors [data-upload-entry='big.bin']")
  end

  test "a file within the quota uploads with no message", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/workbench")

    view
    |> file_input("#upload-form", :context_files, [
      %{name: "small.txt", content: "hi", type: "text/plain"}
    ])
    |> render_upload("small.txt")

    assert has_element?(view, "#workspace-files", "small.txt")
    refute has_element?(view, "#upload-entry-errors")
  end
end
