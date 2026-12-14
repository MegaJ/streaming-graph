defmodule StreamingGraph.HalfEdge do
  @moduledoc """
  Helpers for the two half-edges that represent one directed graph edge.

  An edge `source -[edge_type]-> target` is stored twice: the source holds
  `{:outgoing, edge_type, target}` and the target holds
  `{:incoming, edge_type, source}`. Because a stored half-edge names only the
  *other* endpoint, converting between the two representations always needs the
  id of the node that will store the result.
  """

  alias StreamingGraph.NodeState
  alias StreamingGraph.StandingQuery

  @doc """
  Returns the half-edge the other endpoint stores for the same edge, given the
  id of the endpoint that stored `half_edge`.
  """
  @spec counterpart(NodeState.half_edge(), NodeState.node_id()) :: NodeState.half_edge()
  def counterpart({direction, edge_type, _other_node_id}, holder_node_id) do
    pointing_back(direction, edge_type, holder_node_id)
  end

  @doc """
  Returns the half-edge a node at `node_id` must hold to point back at the node
  that expressed `direction`.
  """
  @spec pointing_back(StandingQuery.direction(), String.t(), NodeState.node_id()) ::
          NodeState.half_edge()
  def pointing_back(:incoming, edge_type, node_id), do: {:outgoing, edge_type, node_id}
  def pointing_back(:outgoing, edge_type, node_id), do: {:incoming, edge_type, node_id}
end
