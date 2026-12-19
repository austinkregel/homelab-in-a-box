defmodule Homelab.Observability.ExporterTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Homelab.Observability.Exporter
  alias Homelab.Test.StubOtlpExporter

  setup do
    url = "http://otlp-#{System.unique_integer([:positive])}.invalid/v1/metrics"
    on_exit(fn -> Exporter.reset_status(:metrics, url) end)
    %{url: url}
  end

  defp exporter!(url, outcomes) do
    agent = start_supervised!(Supervisor.child_spec({Agent, fn -> outcomes end}, id: make_ref()))

    {:ok, state} =
      Exporter.init(%{
        signal: :metrics,
        url: url,
        inner: StubOtlpExporter,
        outcomes: agent,
        test_pid: self()
      })

    state
  end

  defp export_all(state, count) do
    for n <- 1..count, do: Exporter.export([n], :resource, state)
  end

  # Only the lines this test's exporter wrote: other tests run alongside this one.
  defp lines_about(log, url) do
    log |> String.split("\n") |> Enum.filter(&String.contains?(&1, url))
  end

  test "hands the inner exporter its batch and returns its result", %{url: url} do
    state = exporter!(url, [:ok, :error])

    capture_log(fn ->
      assert Exporter.export([:span], :resource, state) == :ok
      assert_received {:exported, [:span]}
      assert Exporter.export([:span], :resource, state) == :error
    end)
  end

  test "a successful first export logs nothing", %{url: url} do
    state = exporter!(url, [:ok, :ok])

    log = capture_log(fn -> export_all(state, 2) end)

    assert lines_about(log, url) == []
    assert Exporter.status(:metrics, url) == :ok
  end

  test "a run of failures logs one error naming the signal and the URL", %{url: url} do
    state = exporter!(url, [:error, :failed_retryable, :error, :failed_not_retryable])

    log = capture_log(fn -> export_all(state, 4) end)

    assert [line] = lines_about(log, url)
    assert line =~ "[error]"
    assert line =~ "OpenTelemetry metrics export to #{url} is failing"
    assert Exporter.status(:metrics, url) == :failing
  end

  test "recovering logs once, and failing again logs again", %{url: url} do
    state = exporter!(url, [:ok, :error, :error, :ok, :success, :error])

    log = capture_log(fn -> export_all(state, 6) end)

    assert [failing, recovered, failing_again] = lines_about(log, url)
    assert failing =~ "[error]"
    assert failing =~ "is failing"
    assert recovered =~ "[warning]"
    assert recovered =~ "OpenTelemetry metrics export to #{url} is succeeding again."
    assert failing_again =~ "[error]"
    assert failing_again =~ "is failing"
  end

  test "an exporter that raises counts as failing and the raise reaches the caller", %{url: url} do
    state = exporter!(url, [{:raise, "encode failed"}])

    log =
      capture_log(fn ->
        assert_raise RuntimeError, "encode failed", fn ->
          Exporter.export([1], :resource, state)
        end
      end)

    assert [line] = lines_about(log, url)
    assert line =~ "is failing"
    assert Exporter.status(:metrics, url) == :failing
  end

  test "an exporter that fails to start is logged as an error and the raise reaches the SDK",
       %{url: url} do
    log =
      capture_log(fn ->
        assert_raise RuntimeError, "no inets", fn ->
          Exporter.init(%{
            signal: :metrics,
            url: url,
            inner: StubOtlpExporter,
            init_raises: "no inets"
          })
        end
      end)

    assert [line] = lines_about(log, url)
    assert line =~ "[error]"
    assert line =~ "OpenTelemetry metrics exporter for #{url} failed to start"
    assert line =~ "(RuntimeError) no inets"
    assert Exporter.status(:metrics, url) == :failing
  end

  test "each signal and URL keeps its own status", %{url: url} do
    other_url = url <> "/other"
    on_exit(fn -> Exporter.reset_status(:metrics, other_url) end)

    failing = exporter!(url, [:error])
    working = exporter!(other_url, [:ok])

    capture_log(fn ->
      Exporter.export([1], :resource, failing)
      Exporter.export([1], :resource, working)
    end)

    assert Exporter.status(:metrics, url) == :failing
    assert Exporter.status(:metrics, other_url) == :ok
    assert Exporter.status(:logs, url) == nil
  end
end
