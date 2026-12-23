defmodule StreamingGraph.TestingTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing

  @default_graph_id StreamingGraph.default_graph_id()

  setup do
    on_exit(fn ->
      assert :ok = Testing.clear_live_nodes()
    end)

    :ok
  end

  test "quiescence returns immediately when no messages are in flight" do
    assert 0 == InFlightCounter.read()
    assert :ok = Testing.wait_for_quiescence(@default_graph_id, 1_000)
  end

  test "quiescence waits until all sent protocol messages are handled" do
    node_id = NodeId.from_values(["quiescence-wait", System.unique_integer([:positive])])

    assert :ok = NodeRouter.send_to_node(node_id, {:add_label, "Process"})
    assert :ok = Testing.wait_for_quiescence(@default_graph_id, 1_000)
    assert 0 == InFlightCounter.read()
  end

  test "quiescence raises a clear error when the timeout expires" do
    assert :ok = InFlightCounter.increment()

    try do
      assert_raise RuntimeError, ~r/timed out after 30 ms waiting for quiescence/, fn ->
        Testing.wait_for_quiescence(@default_graph_id, 30)
      end
    after
      assert :ok = InFlightCounter.decrement()
    end
  end

  test "quiescence uses the default timeout for the addressed graph" do
    node_id = NodeId.from_values(["testing-graph-id", System.unique_integer([:positive])])

    assert :ok = NodeRouter.send_to_node(node_id, {:add_label, "Marker"})
    assert :ok = Testing.wait_for_quiescence(@default_graph_id)
    assert :ok = Testing.clear_live_nodes(@default_graph_id)
    assert :ok = Testing.clear_live_nodes(1_000)
  end

  describe "clear_live_nodes/0" do
    test "terminates every live node process and empties the node registry" do
      node_ids =
        for index <- 0..2 do
          NodeId.from_values([
            "clear-live-nodes",
            System.unique_integer([:positive]),
            "node-#{index}"
          ])
        end

      Enum.each(node_ids, fn node_id ->
        :ok = NodeRouter.apply_write_operations(node_id, [{:add_label, "Marker"}])
      end)

      table =
        StreamingGraph.Graphs.fetch_component(StreamingGraph.default_graph_id(), :node_table)

      refute [] == NodeRegistry.list_node_ids(table)

      assert :ok = Testing.clear_live_nodes()

      assert [] == NodeRegistry.list_node_ids(table)
    end

    test "a node restarted after the clear starts with pristine state" do
      node_id =
        NodeId.from_values(["clear-live-nodes", System.unique_integer([:positive]), "pristine"])

      :ok =
        NodeRouter.apply_write_operations(node_id, [
          {:add_label, "Before"},
          {:set_property, "before", 1}
        ])

      assert %{labels: labels_before} = NodeRouter.get_node_snapshot(node_id)
      assert MapSet.member?(labels_before, "Before")

      assert :ok = Testing.clear_live_nodes()

      snapshot = NodeRouter.get_node_snapshot(node_id)

      assert snapshot.labels == MapSet.new()
      assert snapshot.properties == %{}
      assert snapshot.half_edges == MapSet.new()
      assert snapshot.standing_query_states == %{}
    end

    test "resets the in-flight counter so later quiescence waits still work" do
      node_id =
        NodeId.from_values(["clear-live-nodes", System.unique_integer([:positive]), "counter"])

      :ok = NodeRouter.apply_write_operations(node_id, [{:add_label, "Marker"}])

      assert :ok = Testing.clear_live_nodes()

      assert 0 == InFlightCounter.read()
      assert :ok = Testing.wait_for_quiescence(@default_graph_id, 1_000)
    end

    test "clears a graph addressed by id and accepts an explicit timeout" do
      node_id =
        NodeId.from_values(["clear-live-nodes", System.unique_integer([:positive]), "by-id"])

      :ok = NodeRouter.apply_write_operations(node_id, [{:add_label, "Marker"}])

      table =
        StreamingGraph.Graphs.fetch_component(StreamingGraph.default_graph_id(), :node_table)

      assert :ok = Testing.clear_live_nodes(StreamingGraph.default_graph_id(), 1_000)
      assert [] == NodeRegistry.list_node_ids(table)

      :ok = NodeRouter.apply_write_operations(node_id, [{:add_label, "Marker"}])
      assert :ok = Testing.clear_live_nodes(StreamingGraph.default_graph_id())
      assert [] == NodeRegistry.list_node_ids(table)

      :ok = NodeRouter.apply_write_operations(node_id, [{:add_label, "Marker"}])
      assert :ok = Testing.clear_live_nodes(1_000)
      assert [] == NodeRegistry.list_node_ids(table)
    end
  end
end
