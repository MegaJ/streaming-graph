defmodule StreamingGraph.Graph.Context do
  @moduledoc """
  The resolved per-graph handles one running graph instance is made of.

  A context is built for a graph id from that graph's live component
  registrations whenever a caller asks `StreamingGraph.Graphs.context/1`, so
  nothing is cached long-term and per-graph component restarts are picked up.
  The struct exists only while its graph is running: every component handle
  (registry name, supervisor pid, ETS table ref, counters ref, manager pid)
  dies with the graph.

  Callers resolve resources through the context on each use and never store a
  context or one of its fields in their own long-lived state.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeRegistry

  @enforce_keys [
    :graph_id,
    :node_registry,
    :node_supervisor,
    :standing_query_table,
    :in_flight_counter,
    :standing_query_manager
  ]

  defstruct [
    :graph_id,
    :node_registry,
    :node_supervisor,
    :standing_query_table,
    :in_flight_counter,
    :standing_query_manager
  ]

  @typedoc "The resolved context of one running graph instance."
  @type t :: %__MODULE__{
          graph_id: Graphs.graph_id(),
          node_registry: NodeRegistry.t(),
          node_supervisor: pid(),
          standing_query_table: :ets.tid(),
          in_flight_counter: InFlightCounter.counters_ref(),
          standing_query_manager: pid()
        }
end
