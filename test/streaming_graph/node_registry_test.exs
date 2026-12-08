defmodule StreamingGraph.NodeRegistryTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing

  test "lists live registered node ids" do
    node_id = NodeId.from_values(["node-registry-list", System.unique_integer([:positive])])

    assert :ok = NodeRouter.send_to_node(node_id, {:add_label, "Live"})
    assert :ok = Testing.wait_for_quiescence(1_000)

    assert node_id in NodeRegistry.list_node_ids()
  end
end
