defmodule StreamingGraph.TestingTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing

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
end
