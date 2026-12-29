defmodule StreamingGraph.TestingTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("testing-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "quiescence returns immediately when no messages are in flight" do
    assert 0 == InFlightCounter.read(@graph_id)
    assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
  end

  test "quiescence waits until all sent protocol messages are handled" do
    node_id = NodeId.from_values(["quiescence-wait", System.unique_integer([:positive])])

    assert :ok = NodeRouter.send_to_node(@graph_id, node_id, {:add_label, "Process"})
    assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
    assert 0 == InFlightCounter.read(@graph_id)
  end

  test "quiescence raises a clear error when the timeout expires" do
    assert :ok = InFlightCounter.increment(@graph_id)

    try do
      assert_raise RuntimeError, ~r/timed out after 30 ms waiting for quiescence/, fn ->
        Testing.wait_for_quiescence(@graph_id, 30)
      end
    after
      assert :ok = InFlightCounter.decrement(@graph_id)
    end
  end

  test "quiescence uses the default timeout for the addressed graph" do
    node_id = NodeId.from_values(["testing-graph-id", System.unique_integer([:positive])])

    assert :ok = NodeRouter.send_to_node(@graph_id, node_id, {:add_label, "Marker"})
    assert :ok = Testing.wait_for_quiescence(@graph_id)
  end
end
