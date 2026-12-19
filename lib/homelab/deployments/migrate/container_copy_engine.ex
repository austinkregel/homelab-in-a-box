defmodule Homelab.Deployments.Migrate.ContainerCopyEngine do
  @moduledoc """
  Copy engine that runs the copy + verify inside a throwaway helper container.

  This is the production engine for adopting real data, because it solves three
  problems the in-process `LocalCopyEngine` can't:

    * **Ownership** — it runs `cp -a` as root, preserving uid/gid (a Postgres data
      dir owned by 999:999 stays owned by 999:999). `File.cp_r` can't do that.
    * **Path translation** — the Docker daemon bind-mounts the source and the
      destination into the helper, so it works no matter where the (possibly
      containerized) plane runs, and Docker auto-creates the destination host
      directory — exactly the `device`-bind dir the managed volume needs.
    * **Verification where the bytes are** — it checksums `/src` and `/dest`
      inside the container and compares, so the proof doesn't depend on the plane
      being able to read either path.

  Returns `{:ok, %{"files", "bytes", "digest", "verified" => true}}` on a verified
  match, `{:error, {:verify_mismatch, :container}}` if the copy didn't match, or
  another `{:error, _}` on a daemon/helper failure. The helper container is always
  removed.

  The helper image is `Homelab.Docker.HelperContainer.image/0`.
  Select this engine with `config :homelab, :migrate_copy_engine,
  Homelab.Deployments.Migrate.ContainerCopyEngine`.
  """

  @behaviour Homelab.Deployments.Migrate.CopyEngine

  alias Homelab.Docker.HelperContainer

  @impl true
  def migrate(source, dest, _opts \\ []) do
    with :ok <- HelperContainer.ensure_image(),
         {:ok, id} <- create(source, dest) do
      result = run_and_collect(id)
      _ = HelperContainer.remove(id)
      result
    end
  end

  # --- pure helpers (unit-tested) -------------------------------------------

  @doc "The host bind specs mounting the source read-only and the dest writable."
  def binds(source, dest), do: ["#{source}:/src:ro", "#{dest}:/dest"]

  @doc """
  The in-container script: clear dest, `cp -a` (ownership-preserving) the source
  in, checksum both trees, and fail with exit 3 if they differ. Prints a RESULT
  line the engine parses.
  """
  def build_script do
    """
    set -eu
    rm -rf /dest/* /dest/.[!.]* 2>/dev/null || true
    cp -a /src/. /dest/
    cd /src && find . -type f -exec sha256sum {} ';' | sort > /tmp/s
    cd /dest && find . -type f -exec sha256sum {} ';' | sort > /tmp/d
    diff /tmp/s /tmp/d >/dev/null || { echo VERIFY_MISMATCH; exit 3; }
    echo "RESULT files=$(wc -l < /tmp/s) kbytes=$(du -sk /src | cut -f1) digest=$(sha256sum < /tmp/s | cut -d' ' -f1)"
    """
  end

  @doc "Parses the helper's RESULT line into a proof map, or `:error`."
  def parse_result(log) when is_binary(log) do
    case Regex.run(~r/RESULT files=(\d+) kbytes=(\d+) digest=([0-9a-f]+)/, log) do
      [_, files, kbytes, digest] ->
        kb = String.to_integer(kbytes)

        {:ok,
         %{
           "files" => String.to_integer(files),
           "bytes" => kb * 1024,
           "kbytes" => kb,
           "digest" => digest,
           "verified" => true
         }}

      _ ->
        :error
    end
  end

  # --- daemon orchestration -------------------------------------------------

  defp run_and_collect(id) do
    with :ok <- HelperContainer.start(id),
         {:ok, status} <- HelperContainer.wait(id),
         {:ok, log} <- HelperContainer.logs(id) do
      interpret(status, log)
    end
  end

  defp interpret(0, log) do
    case parse_result(log) do
      {:ok, proof} -> {:ok, proof}
      :error -> {:error, {:helper_no_result, log}}
    end
  end

  defp interpret(3, _log), do: {:error, {:verify_mismatch, :container}}

  defp interpret(status, log),
    do: {:error, {:helper_failed, status, HelperContainer.tail(log)}}

  defp create(source, dest) do
    HelperContainer.create_from(%{
      "Image" => HelperContainer.image(),
      "Cmd" => ["/bin/sh", "-c", build_script()],
      "Tty" => true,
      "HostConfig" => %{"Binds" => binds(source, dest), "AutoRemove" => false}
    })
  end
end
