defmodule StreamingGraph.HalfEdgeTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.HalfEdge
  alias StreamingGraph.NodeId

  test "counterpart/2 returns the half-edge stored at the other endpoint" do
    source_id = NodeId.from_values(["half-edge-source", System.unique_integer([:positive])])
    target_id = NodeId.from_values(["half-edge-target", System.unique_integer([:positive])])

    forward_half_edge = {:outgoing, "EVENT", target_id}

    assert HalfEdge.counterpart(forward_half_edge, source_id) ==
             {:incoming, "EVENT", source_id}

    assert HalfEdge.counterpart({:incoming, "NEXT", source_id}, target_id) ==
             {:outgoing, "NEXT", target_id}
  end

  test "pointing_back/3 swaps the direction and keeps the given node id" do
    node_id = NodeId.from_values(["half-edge-back", System.unique_integer([:positive])])

    assert HalfEdge.pointing_back(:incoming, "EVENT", node_id) == {:outgoing, "EVENT", node_id}
    assert HalfEdge.pointing_back(:outgoing, "EVENT", node_id) == {:incoming, "EVENT", node_id}
  end
end
