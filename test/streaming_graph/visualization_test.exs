defmodule StreamingGraph.VisualizationTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing
  alias StreamingGraph.Visualization
  alias StreamingGraph.Visualization.NodeDetail

  test "get_node_detail returns projected detail for a live node without starting others" do
    node_id = NodeId.from_values(["visualization", "file", System.unique_integer([:positive])])

    neighbor_id =
      NodeId.from_values(["visualization", "neighbor", System.unique_integer([:positive])])

    missing_node_id =
      NodeId.from_values(["visualization", "missing", System.unique_integer([:positive])])

    assert :ok =
             NodeRouter.apply_write_operations(node_id, [
               {:set_property, "path", "/tmp/secret.txt"},
               {:add_label, "File"},
               {:add_half_edge, {:outgoing, "EVENT", neighbor_id}}
             ])

    assert {:ok, %NodeDetail{} = detail} = Visualization.get_node_detail(node_id)
    assert detail.node_id == node_id
    assert detail.node_id_string == NodeId.to_string(node_id)
    assert detail.properties == %{"path" => "/tmp/secret.txt"}
    assert detail.labels == ["File"]

    assert detail.half_edges == [
             %{
               direction: :outgoing,
               edge_type: "EVENT",
               other_node_id: neighbor_id,
               other_node_id_string: NodeId.to_string(neighbor_id)
             }
           ]

    assert [] == Registry.lookup(NodeRegistry, missing_node_id)
    assert {:error, :not_started} == Visualization.get_node_detail(missing_node_id)
    assert [] == Registry.lookup(NodeRegistry, missing_node_id)
  end

  test "list_node_details returns live nodes only and does not start missing nodes" do
    missing_node_id =
      NodeId.from_values(["visualization", "never-started", System.unique_integer([:positive])])

    node_id = NodeId.from_values(["visualization", "listed", System.unique_integer([:positive])])

    other_node_id =
      NodeId.from_values(["visualization", "listed-other", System.unique_integer([:positive])])

    assert :ok = NodeRouter.apply_write_operations(node_id, [{:add_label, "A"}])
    assert :ok = NodeRouter.apply_write_operations(other_node_id, [{:add_label, "B"}])

    details = Visualization.list_node_details()
    detail_ids = Enum.map(details, & &1.node_id)

    assert node_id in detail_ids
    assert other_node_id in detail_ids
    refute missing_node_id in detail_ids
    assert Enum.all?(details, &match?(%NodeDetail{}, &1))
    assert [] == Registry.lookup(NodeRegistry, missing_node_id)
  end

  test "get_node_detail is safe when a node exits mid-read" do
    node_id =
      NodeId.from_values(["visualization", "exit-mid-read", System.unique_integer([:positive])])

    assert :ok =
             NodeRouter.apply_write_operations(node_id, [{:set_property, "name", "temporary"}])

    assert [{node_pid, nil}] = Registry.lookup(NodeRegistry, node_id)

    :sys.suspend(node_pid)
    Process.exit(node_pid, :kill)

    assert {:error, :not_started} == Visualization.get_node_detail(node_id)
    assert :ok = Testing.wait_for_quiescence(1_000)
  end
end
