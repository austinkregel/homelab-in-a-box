defmodule Homelab.Observability.LogMetadataTest do
  use ExUnit.Case, async: true

  alias Homelab.Observability.LogMetadata

  describe "clean/2" do
    test "mfa becomes Module.function/arity" do
      assert LogMetadata.clean(:mfa, {Homelab.Deployments, :update_status, 3}) ==
               "Homelab.Deployments.update_status/3"

      assert LogMetadata.clean(:mfa, {:gen_server, :call, 2}) == ":gen_server.call/2"
    end

    test "domain becomes its parts joined with dots" do
      assert LogMetadata.clean(:domain, [:elixir]) == "elixir"
      assert LogMetadata.clean(:domain, [:otp, :sasl]) == "otp.sasl"
    end

    test "a printable charlist becomes a string" do
      assert LogMetadata.clean(:file, ~c"lib/homelab/backups.ex") == "lib/homelab/backups.ex"
    end

    test "a crash reason becomes the formatted exception with its stacktrace" do
      stacktrace = [{Homelab.Backups, :run, 1, [file: ~c"lib/homelab/backups.ex", line: 12]}]
      cleaned = LogMetadata.clean(:crash_reason, {%RuntimeError{message: "boom"}, stacktrace})

      assert cleaned =~ "** (RuntimeError) boom"
      assert cleaned =~ "lib/homelab/backups.ex:12: Homelab.Backups.run/1"
    end

    test "an exit crash reason is formatted as an exit" do
      assert LogMetadata.clean(:crash_reason, {:killed, []}) =~ "** (exit) killed"
    end

    test "scalars are kept as they are" do
      assert LogMetadata.clean(:line, 42) == 42
      assert LogMetadata.clean(:request_id, "F1x") == "F1x"
      assert LogMetadata.clean(:module, Homelab.Backups) == Homelab.Backups
      assert LogMetadata.clean(:retry, true) == true
    end

    test "pids, tuples, maps and non-printable lists become their inspect text" do
      pid = self()
      assert LogMetadata.clean(:pid, pid) == inspect(pid)
      assert LogMetadata.clean(:reason, {:error, :econnrefused}) == "{:error, :econnrefused}"
      assert LogMetadata.clean(:opts, %{a: 1}) == "%{a: 1}"
      assert LogMetadata.clean(:bytes, [0, 255, 1]) == "[0, 255, 1]"
      assert LogMetadata.clean(:list, []) == "[]"
    end

    test "time, gl, report_cb and otel_scope are left for the handler" do
      report_cb = &inspect/1
      assert LogMetadata.clean(:time, 1_700_000_000_000_000) == 1_700_000_000_000_000
      assert LogMetadata.clean(:gl, self()) == self()
      assert LogMetadata.clean(:report_cb, report_cb) == report_cb

      assert LogMetadata.clean(:otel_scope, {:instrumentation_scope, "a", "1", ""}) ==
               {:instrumentation_scope, "a", "1", ""}
    end
  end

  test "filter/2 rewrites every metadata value of the event" do
    event = %{
      level: :error,
      msg: {:string, "x"},
      meta: %{mfa: {Homelab.Backups, :run, 1}, file: ~c"lib/homelab/backups.ex", gl: self()}
    }

    assert %{meta: meta, msg: {:string, "x"}} = LogMetadata.filter(event, [])
    assert meta == %{mfa: "Homelab.Backups.run/1", file: "lib/homelab/backups.ex", gl: self()}
  end
end
