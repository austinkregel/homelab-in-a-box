defmodule Homelab.Deployments.ReleaseStepCrashTest do
  @moduledoc """
  A step that raises while it holds the environment of the deployment records what went
  wrong, with the names of the variables and none of their values.
  """

  # Not async: the handler registry is application env.
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory

  alias Homelab.Deployments.{Environment, ReleaseRunner, Releases}

  @secret "hunter2-in-the-clear"

  # Reads the environment, and raises about it: the step in `run`, or in `compensate`.
  defmodule RaisingHandler do
    @behaviour Homelab.Deployments.ReleaseStep.Handler

    @impl true
    def run(%{type: :network}, _ctx), do: {:ok, %{}}
    def run(_step, ctx), do: boom(ctx)

    @impl true
    def compensate(_step, ctx), do: boom(ctx)

    defp boom(%{deployment: deployment}) do
      {:ok, env} = Environment.values(deployment)
      Map.fetch!(%{env: env}, :missing)
    end
  end

  setup do
    handlers = Application.fetch_env!(:homelab, :release_step_handlers)
    Application.put_env(:homelab, :release_step_handlers, %{default: RaisingHandler})
    on_exit(fn -> Application.put_env(:homelab, :release_step_handlers, handlers) end)

    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  test "neither the step, the release, the activity log nor the log has a value" do
    deployment = insert(:deployment, env_vars: env_vars(%{"DB_PASSWORD" => @secret}))

    {:ok, release} =
      Releases.plan_release(deployment, [%{type: :network}, %{type: :app_container}])

    log = capture_log(fn -> ReleaseRunner.run(release.id, owner: "test") end)
    assert log =~ ~s(%{env: %{"DB_PASSWORD" => "[hidden]"}})
    refute log =~ @secret

    release = Releases.get_release(release.id)
    assert [%{status: :compensation_failed}, %{status: :failed}] = release.steps
    assert release.error_message =~ "key: :missing"

    for table <- ~w(releases release_steps activity_logs) do
      %{rows: rows} = Repo.query!("SELECT row_to_json(t)::text FROM #{table} t")
      assert rows != []
      refute inspect(rows, limit: :infinity, printable_limit: :infinity) =~ @secret
    end
  end
end
