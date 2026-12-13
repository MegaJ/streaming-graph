defmodule StreamingGraph.Testing.HalfEdge do
  @moduledoc """
  Named view of one half-edge in the brute-force matcher's input graph.

  The engine stores half-edges as `{direction, edge_type, neighbor_id}` tuples
  (see `StreamingGraph.NodeState`). The oracle normalizes them to this struct so
  matching code reads named fields and function heads can match on the type.
  """

  @type direction :: :incoming | :outgoing
  @type neighbor_id :: term()

  @type t :: %__MODULE__{
          direction: direction(),
          edge_type: String.t(),
          neighbor_id: neighbor_id()
        }

  @enforce_keys [:direction, :edge_type, :neighbor_id]
  defstruct [:direction, :edge_type, :neighbor_id]

  @doc """
  Builds a half-edge from the engine's tuple representation.
  """
  @spec from_tuple({direction(), String.t(), neighbor_id()}) :: t()
  def from_tuple({direction, edge_type, neighbor_id}) do
    %__MODULE__{direction: direction, edge_type: edge_type, neighbor_id: neighbor_id}
  end
end
