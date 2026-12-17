defmodule Homelab.Services.WorkbenchJanitorTest do
  # async: false — the janitor is a named singleton and this test mutates the
  # process-global :workbench app env.
  use ExUnit.Case, async: false

  alias Homelab.Services.WorkbenchJanitor
  alias Homelab.Workbench

  setup do
    root = Path.join(System.tmp_dir!(), "janitor-test-#{System.unique_integer([:positive])}")
    prev = Application.get_env(:homelab, :workbench)

    # ttl_hours: 0 makes every existing workspace immediately stale.
    Application.put_env(:homelab, :workbench, root: root, quota_bytes: 1_000, ttl_hours: 0)

    on_exit(fn ->
      File.rm_rf(root)
      Application.put_env(:homelab, :workbench, prev)
    end)

    {:ok, root: root, user_id: System.unique_integer([:positive])}
  end

  test "purges stale workspaces on its interval", %{user_id: uid} do
    src = Path.join(System.tmp_dir!(), "janitor-src-#{System.unique_integer([:positive])}")
    File.write!(src, "data")
    on_exit(fn -> File.rm(src) end)

    assert {:ok, _} = Workbench.add_file(uid, "f.txt", src)
    assert File.dir?(Workbench.workspace_dir(uid))

    # A short interval so the first scheduled purge fires almost immediately.
    pid = start_supervised!({WorkbenchJanitor, interval: 10})
    await_scheduled_purge(pid)

    refute File.dir?(Workbench.workspace_dir(uid))
  end

  # Returns once the janitor has finished handling a `:purge` its own timer sent. The
  # debug function sees the janitor's events through `:sys`: `{:in, :purge}` as the
  # message arrives and `{:noreply, state}` once `handle_info/2` has returned.
  defp await_scheduled_purge(pid) do
    test = self()

    :sys.install(
      pid,
      {fn
         :waiting, {:in, :purge}, _name ->
           :purging

         :purging, {:noreply, _state}, _name ->
           send(test, :purged)
           :done

         phase, _event, _name ->
           phase
       end, :waiting}
    )

    assert_receive :purged, 5_000
  end
end
