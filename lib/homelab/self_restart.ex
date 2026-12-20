defmodule Homelab.SelfRestart do
  @moduledoc """
  HIAB restarting itself, for a setting it reads only when it starts.

  It is refused while there is work a restart would interrupt: a release, or a backup or a
  restore.
  """

  import Ecto.Query

  alias Homelab.Backups.{BackupJob, RestoreRun}
  alias Homelab.Deployments.Release
  alias Homelab.{Repo, SelfContainer}

  @type refusal :: :not_in_a_container | {:busy, [String.t()]}

  @doc "Whether `run/0` would be refused, and why."
  @spec check() :: :ok | {:error, refusal()}
  def check do
    cond do
      is_nil(SelfContainer.id()) -> {:error, :not_in_a_container}
      (work = running()) != [] -> {:error, {:busy, work}}
      true -> :ok
    end
  end

  @doc "Restarts HIAB. Returns only when it is refused, or when the daemon answers first."
  @spec run() :: :ok | {:error, refusal() | term()}
  def run do
    with :ok <- check(), do: SelfContainer.restart()
  end

  @doc "Why HIAB was not restarted, as a sentence."
  @spec describe(term()) :: String.t()
  def describe(:not_in_a_container),
    do: "HIAB does not run in a container, so it cannot restart itself. Restart it yourself."

  def describe({:busy, work}),
    do: "HIAB cannot restart while work is running: #{Enum.join(work, ", ")}."

  def describe(reason), do: "HIAB could not be restarted: #{inspect(reason)}"

  defp running do
    active = Release.active_statuses()

    [
      {"deployment", from(r in Release, where: r.status in ^active)},
      {"backup", from(b in BackupJob, where: b.status == :running)},
      {"restore", from(r in RestoreRun, where: r.status == :running)}
    ]
    |> Enum.map(fn {what, query} -> {what, Repo.aggregate(query, :count)} end)
    |> Enum.reject(fn {_what, count} -> count == 0 end)
    |> Enum.map(fn {what, count} -> "#{count} #{what}#{if count > 1, do: "s"}" end)
  end
end
