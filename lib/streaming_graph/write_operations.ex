defmodule StreamingGraph.WriteOperations do
  @moduledoc """
  Pure, idempotent mutations of a single node's state.

  Every operation reports whether it changed the state so callers can re-evaluate
  standing queries only when new facts actually arrived.
  """

  alias StreamingGraph.NodeState

  @doc "Applies one write operation, returning `:unchanged` when it adds no new fact."
  @spec apply_write_operation(NodeState.t(), term()) :: {:changed, NodeState.t()} | :unchanged
  def apply_write_operation(node_state, {:set_property, property_key, value})
      when is_binary(property_key) do
    case Map.fetch(node_state.properties, property_key) do
      {:ok, ^value} ->
        :unchanged

      _previous_value ->
        {:changed,
         %{node_state | properties: Map.put(node_state.properties, property_key, value)}}
    end
  end

  def apply_write_operation(node_state, {:add_label, label}) when is_binary(label) do
    if MapSet.member?(node_state.labels, label) do
      :unchanged
    else
      {:changed, %{node_state | labels: MapSet.put(node_state.labels, label)}}
    end
  end

  # Edges are only added today. If half-edge removal is added later, it must also
  # drop the neighbor from SubpatternState.subscribed_neighbors and from both
  # neighbors_by_answer buckets.
  def apply_write_operation(node_state, {:add_half_edge, {direction, edge_type, other_node_id}})
      when direction in [:outgoing, :incoming] and is_binary(edge_type) and
             is_binary(other_node_id) and byte_size(other_node_id) == 16 do
    half_edge = {direction, edge_type, other_node_id}

    if MapSet.member?(node_state.half_edges, half_edge) do
      :unchanged
    else
      {:changed, %{node_state | half_edges: MapSet.put(node_state.half_edges, half_edge)}}
    end
  end
end
