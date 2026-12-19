defmodule Homelab.Observability.RootSampler do
  @moduledoc """
  Decides whether a span that starts a new trace is kept.

  A client span (a database query, a Docker API call) is kept only inside a trace that
  something else started: a request, a LiveView event, an Oban job, a release step. On
  its own it is HIAB polling, and the background loops (the reconciler, the metrics
  collector) would otherwise start a trace for every query and every Docker call they
  make. Every other root span is kept.

  Used as the `root` of the SDK's `parent_based` sampler, so a span with a parent
  follows its parent's decision and never reaches this module. `OTEL_TRACES_SAMPLER`
  replaces the whole sampler when it is set.
  """

  @behaviour :otel_sampler

  @impl true
  def setup(_opts), do: []

  @impl true
  def description(_config), do: "HomelabRootSampler{client roots dropped}"

  @impl true
  def should_sample(_ctx, _trace_id, _links, _span_name, :client, _attributes, _config),
    do: {:drop, [], []}

  def should_sample(_ctx, _trace_id, _links, _span_name, _kind, _attributes, _config),
    do: {:record_and_sample, [], []}
end
