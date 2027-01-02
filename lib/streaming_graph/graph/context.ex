defmodule StreamingGraph.Graph.Context do
  @moduledoc """
  The resolved per-graph handles one running graph instance is made of.

  A context is built for a graph id from that graph's live component
  registrations whenever a caller asks `StreamingGraph.Graphs.fetch_context/1`,
  so nothing is cached long-term and per-graph component restarts are picked up.
  It is useful for inspecting or debugging a whole graph at once; normal callers
  resolve only the component they need with `StreamingGraph.Graphs.fetch_component/2`.
  The struct exists only while its graph is running: every component handle
  (registry pid, supervisor pid, ETS table ref, atomics ref, manager pid)
  dies with the graph.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeRegistry

  @enforce_keys [
    :graph_id,
    :node_registry,
    :node_table,
    :node_supervisor,
    :standing_query_table,
    :in_flight_counter,
    :standing_query_manager,
    :persistence_store
  ]

  defstruct [
    :graph_id,
    :node_registry,
    :node_table,
    :node_supervisor,
    :standing_query_table,
    :in_flight_counter,
    :standing_query_manager,
    :persistence_store
  ]

  @typedoc "The resolved context of one running graph instance."
  @type t :: %__MODULE__{
          graph_id: Graphs.graph_id(),
          node_registry: pid(),
          node_table: NodeRegistry.table(),
          node_supervisor: pid(),
          standing_query_table: :ets.tid(),
          in_flight_counter: InFlightCounter.atomics_ref(),
          standing_query_manager: pid(),
          persistence_store: StreamingGraph.Persistence.Store.Handle.t()
        }
end
