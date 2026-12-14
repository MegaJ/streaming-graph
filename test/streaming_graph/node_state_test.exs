defmodule StreamingGraph.NodeStateTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeState
  alias StreamingGraph.SubpatternReference

  test "a new node state has empty string-keyed properties and set-like collections" do
    node_id = NodeId.from_values(["node"])
    node_state = %NodeState{node_id: node_id}

    assert node_state.node_id == node_id
    assert node_state.properties == %{}
    assert node_state.labels == MapSet.new()
    assert node_state.half_edges == MapSet.new()
    assert node_state.standing_query_states == %{}
  end

  test "a node state holds all five documented fields" do
    node_id = NodeId.from_values(["node-with-state"])
    other_node_id = NodeId.from_values(["other-node"])
    half_edge = {:outgoing, "EVENT", other_node_id}

    standing_query_states = %{
      %SubpatternReference{standing_query_id: "query-1", subpattern_id: "root"} =>
        :placeholder_state
    }

    node_state = %NodeState{
      node_id: node_id,
      properties: %{"pid" => 42},
      labels: MapSet.new(["Process"]),
      half_edges: MapSet.new([half_edge]),
      standing_query_states: standing_query_states
    }

    assert node_state.node_id == node_id
    assert node_state.properties == %{"pid" => 42}
    assert MapSet.to_list(node_state.labels) == ["Process"]
    assert MapSet.to_list(node_state.half_edges) == [half_edge]
    assert node_state.standing_query_states == standing_query_states
  end
end
