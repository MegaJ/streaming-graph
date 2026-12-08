defmodule StreamingGraph.NodeState do
  @moduledoc """
  In-memory state of one graph node.

  Properties and standing-query states are maps; labels and half-edges are sets,
  so replaying a write operation never changes the resulting state.
  """

  alias StreamingGraph.StandingQuery
  alias StreamingGraph.SubpatternState

  @type node_id :: <<_::128>>
  @type direction :: :outgoing | :incoming
  @type half_edge :: {direction(), edge_type :: String.t(), other_node_id :: node_id()}
  @type standing_query_state_key ::
          {StandingQuery.standing_query_id(), StandingQuery.subpattern_id()}
  @type standing_query_states :: %{optional(standing_query_state_key()) => SubpatternState.t()}

  @type t :: %__MODULE__{
          node_id: node_id() | nil,
          properties: %{String.t() => term()},
          labels: MapSet.t(String.t()),
          half_edges: MapSet.t(half_edge()),
          standing_query_states: standing_query_states()
        }

  defstruct [
    :node_id,
    properties: %{},
    labels: MapSet.new(),
    half_edges: MapSet.new(),
    standing_query_states: %{}
  ]
end
