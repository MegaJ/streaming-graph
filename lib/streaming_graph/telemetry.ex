defmodule StreamingGraph.Telemetry do
  @moduledoc """
  Core telemetry event contract for `StreamingGraph`.

  Events follow the `:telemetry` convention: an event name, a map of
  measurements (numbers) and a map of metadata. The helpers in this module keep
  event names and their measurement and metadata shapes in one place so
  emitters and consumers cannot drift.

  ## Events

  ### Node lifecycle

  * `[:streaming_graph, :node, :started]` - emitted once when a graph node
    GenServer starts. Measurements: `%{count: 1}`. Metadata:
    `%{node_id: node_id}`, where `node_id` is the canonical binary id.

  ### Standing queries

  Reserved for later observability work; this module does not emit them yet.

  * `[:streaming_graph, :standing_query, :registered]`
  * `[:streaming_graph, :standing_query, :unregistered]`
  * `[:streaming_graph, :standing_query, :match]`
  * `[:streaming_graph, :standing_query, :output_error]`

  ### Watermarks

  Reserved until the watermark work in `docs/ARCHITECTURE.md` lands; this
  module does not emit it yet.

  * `[:streaming_graph, :watermark, :committed]`

  Use `event_name/1` to look a name up by key and `node_started/1` to emit the
  node lifecycle event.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeState

  @typedoc "A telemetry event name."
  @type event_name :: [atom()]

  @typedoc "Numeric telemetry measurements."
  @type measurements :: %{atom() => number()}

  @typedoc "Telemetry metadata."
  @type metadata :: map()

  @node_started [:streaming_graph, :node, :started]
  @standing_query_registered [:streaming_graph, :standing_query, :registered]
  @standing_query_unregistered [:streaming_graph, :standing_query, :unregistered]
  @standing_query_match [:streaming_graph, :standing_query, :match]
  @standing_query_output_error [:streaming_graph, :standing_query, :output_error]
  @watermark_committed [:streaming_graph, :watermark, :committed]

  @event_names %{
    node_started: @node_started,
    standing_query_registered: @standing_query_registered,
    standing_query_unregistered: @standing_query_unregistered,
    standing_query_match: @standing_query_match,
    standing_query_output_error: @standing_query_output_error,
    watermark_committed: @watermark_committed
  }

  @doc """
  Returns the event name registered under `event_key`.

  Keys: `:node_started`, `:standing_query_registered`,
  `:standing_query_unregistered`, `:standing_query_match`,
  `:standing_query_output_error`, and `:watermark_committed`.
  """
  @spec event_name(atom()) :: event_name()
  def event_name(event_key), do: Map.fetch!(@event_names, event_key)

  @doc """
  Emits `[:streaming_graph, :node, :started]` for a node that just started in
  the addressed graph.

  Measurements are `%{count: 1}` and metadata is
  `%{graph_id: graph_id, node_id: node_id}`.
  """
  @spec node_started(Graphs.graph_id(), NodeState.node_id()) :: :ok
  def node_started(graph_id, node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    # `:count` is the measurement key that counter metrics aggregate. Each event
    # is one node start, so the measurement is 1, not a running total.
    :telemetry.execute(event_name(:node_started), %{count: 1}, %{
      graph_id: graph_id,
      node_id: node_id
    })
  end

  @doc "Transitional shim: emits the node lifecycle event for the default graph."
  @spec node_started(NodeState.node_id()) :: :ok
  def node_started(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    node_started(StreamingGraph.default_graph_id(), node_id)
  end
end
