defmodule Homelab.Observability.AlertRulesTest do
  @moduledoc """
  The vmalert rules in `observability/vmalert` select only what HIAB exports. A metric or
  a status renamed in the app would otherwise leave a rule that matches nothing and never
  fires.
  """
  use ExUnit.Case, async: true

  alias Homelab.Backups.BackupJob
  alias Homelab.Deployments.{Deployment, Release}
  alias Homelab.Observability
  alias Homelab.Observability.MetricsBridge

  @rules_dir Path.expand("../../../observability/vmalert", __DIR__)

  @statuses %{
    "homelab.release.finished" => Release.terminal_statuses(),
    "homelab.backup.finished" => [:completed, :failed],
    "homelab.deployments" => Ecto.Enum.values(Deployment, :status)
  }

  defp rules(file) do
    %{"groups" => groups} = YamlElixir.read_from_file!(Path.join(@rules_dir, file))
    for group <- groups, rule <- group["rules"], do: {rule["alert"], rule["expr"]}
  end

  # Each `metric.name{selector}` in a MetricsQL expression, as `{name, selector}`.
  defp selectors(expr) do
    ~r/([a-z_]+(?:\.[a-z_]+)+)\{([^}]*)\}/
    |> Regex.scan(expr)
    |> Enum.map(fn [_, name, selector] -> {name, selector} end)
  end

  defp exported_names do
    metrics = Enum.map(HomelabWeb.Telemetry.otlp_metrics(), &MetricsBridge.instrument_name/1)
    observed = Enum.map(HomelabWeb.Telemetry.otlp_observations(), &elem(&1, 0))
    Enum.map(metrics ++ observed, &Atom.to_string/1)
  end

  test "every metric rule selects a metric HIAB exports, under HIAB's service name" do
    exported = exported_names()

    for {alert, expr} <- rules("hiab.rules.yml") do
      selectors = selectors(expr)
      assert selectors != [], "#{alert} selects no metric"

      for {name, selector} <- selectors do
        assert name in exported, "#{alert} selects #{name}, which HIAB does not export"

        assert selector =~ ~s("service.name"="#{Observability.service_name()}"),
               "#{alert} does not select HIAB's own #{name}"
      end
    end
  end

  test "every status a rule selects is one the metric is exported with" do
    for {alert, expr} <- rules("hiab.rules.yml"),
        {name, selector} <- selectors(expr),
        [_, status] <- Regex.scan(~r/status="([^"]*)"/, selector) do
      assert status in Enum.map(Map.fetch!(@statuses, name), &Atom.to_string/1),
             "#{alert} selects #{name} with status #{status}, which it never has"
    end

    assert Enum.all?(@statuses["homelab.backup.finished"], fn status ->
             status in Ecto.Enum.values(BackupJob, :status)
           end)
  end

  test "the log rule selects HIAB's own errors" do
    for {alert, expr} <- rules("hiab-logs.rules.yml") do
      assert expr =~ ~s("service.name":="#{Observability.service_name()}"), alert
      assert expr =~ "severity_number:>=17", alert
    end
  end
end
