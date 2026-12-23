defmodule StreamingGraph.TestingTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing

  setup do
    on_exit(fn ->
      assert :ok = Testing.clear_live_nodes()
    end)

    :ok
  end

  test "quiescence returns immediately when no messages are in flight" do
    assert 0 == InFlightCounter.read()
    assert :ok = Testing.wait_for_quiescence(1_000)
  end

  test "quiescence waits until all sent protocol messages are handled" do
    node_id = NodeId.from_values(["quiescence-wait", System.unique_integer([:positive])])

    assert :ok = NodeRouter.send_to_node(node_id, {:add_label, "Process"})
    assert :ok = Testing.wait_for_quiescence(1_000)
    assert 0 == InFlightCounter.read()
  end

  test "quiescence raises a clear error when the timeout expires" do
    assert :ok = InFlightCounter.increment()

    try do
      assert_raise RuntimeError, ~r/timed out after 30 ms waiting for quiescence/, fn ->
        Testing.wait_for_quiescence(30)
      end
    after
      assert :ok = InFlightCounter.decrement()
    end
  end

  test "the graph-id shim variants operate on the default graph" do
    node_id = NodeId.from_values(["testing-shim-default", System.unique_integer([:positive])])

    assert :ok = NodeRouter.send_to_node(node_id, {:add_label, "Marker"})
    assert :ok = Testing.wait_for_quiescence(StreamingGraph.default_graph_id())
    assert :ok = Testing.clear_live_nodes(StreamingGraph.default_graph_id())
    assert :ok = Testing.clear_live_nodes(1_000)
    assert :ok = Testing.wait_for_quiescence(1_000)
  end

  describe "one graph's helpers never wait on or clear another graph" do
    setup do
      graph_a_id = "testing-isolation-a-#{System.unique_integer([:positive])}"
      graph_b_id = "testing-isolation-b-#{System.unique_integer([:positive])}"

      assert {:ok, _graph_supervisor_pid} = StreamingGraph.start_graph(graph_a_id)
      assert {:ok, _graph_supervisor_pid} = StreamingGraph.start_graph(graph_b_id)

      on_exit(fn ->
        StreamingGraph.stop_graph(graph_a_id)
        StreamingGraph.stop_graph(graph_b_id)
      end)

      %{graph_a_id: graph_a_id, graph_b_id: graph_b_id}
    end

    test "quiescence of graph B returns while graph A still has in-flight work", %{
      graph_a_id: graph_a_id,
      graph_b_id: graph_b_id
    } do
      assert :ok = InFlightCounter.increment(graph_a_id)

      assert :ok = Testing.wait_for_quiescence(graph_b_id, 50)
      assert :ok = Testing.wait_for_quiescence(graph_b_id)

      assert_raise RuntimeError, ~r/timed out after 10 ms waiting for quiescence/, fn ->
        Testing.wait_for_quiescence(graph_a_id, 10)
      end
    end

    test "clear_live_nodes of graph B leaves graph A's nodes and count alone", %{
      graph_a_id: graph_a_id,
      graph_b_id: graph_b_id
    } do
      node_id = NodeId.from_values(["testing-isolation-node", System.unique_integer([:positive])])

      assert :ok = NodeRouter.send_to_node(graph_a_id, node_id, {:add_label, "Kept"})
      assert :ok = Testing.wait_for_quiescence(graph_a_id)
      assert [^node_id] = NodeRegistry.list_node_ids(graph_a_id)

      assert :ok = InFlightCounter.increment(graph_a_id)

      assert :ok = Testing.clear_live_nodes(graph_b_id)

      assert [^node_id] = NodeRegistry.list_node_ids(graph_a_id)
      assert 1 == InFlightCounter.read(graph_a_id)
    end
  end

  test "clear_live_nodes raises when a node registration cannot be terminated" do
    graph_id = "testing-test-stubborn-#{System.unique_integer([:positive])}"

    stub_node_id =
      NodeId.from_values(["testing-test-stubborn", System.unique_integer([:positive])])

    assert {:ok, _graph_supervisor_pid} = StreamingGraph.start_graph(graph_id)

    # The test process registers itself as the graph's node, so the node stays
    # "live" and cannot be terminated by the graph's node supervisor.
    assert {:ok, _owner_pid} = Registry.register(NodeRegistry, {graph_id, stub_node_id}, nil)

    on_exit(fn -> StreamingGraph.stop_graph(graph_id) end)

    assert_raise RuntimeError, ~r/timed out after 10 ms clearing live nodes/, fn ->
      Testing.clear_live_nodes(graph_id, 10)
    end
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

      refute [] == NodeRegistry.list_node_ids()

      assert :ok = Testing.clear_live_nodes()

      assert [] == NodeRegistry.list_node_ids()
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
      assert :ok = Testing.wait_for_quiescence(1_000)
    end
  end
end
