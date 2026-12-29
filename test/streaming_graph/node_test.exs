defmodule StreamingGraph.NodeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.Node
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("node-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "start_link registers the node through the registry via tuple" do
    node_id = unique_node_id("direct-start")
    assert {:ok, node_pid} = Node.start_link(@graph_id, node_id)
    Process.unlink(node_pid)
    on_exit(fn -> GenServer.stop(node_pid, :normal, 1_000) end)

    table = StreamingGraph.Graphs.fetch_component(@graph_id, :node_table)
    assert [{^node_id, ^node_pid}] = :ets.lookup(table, node_id)
    assert node_pid == GenServer.whereis(NodeRegistry.via_tuple(table, node_id))
    assert {:error, {:already_started, ^node_pid}} = Node.start_link(@graph_id, node_id)

    node_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)
    assert node_snapshot.node_id == node_id
  end

  test "child specs mark node processes as temporary" do
    assert %{restart: :temporary} = Node.child_spec(@graph_id, unique_node_id("temporary-child"))
  end

  test "write casts update state and release their in-flight count" do
    node_id = unique_node_id("write-casts")
    other_node_id = NodeId.from_values(["write-cast-neighbor"])

    assert :ok = NodeRouter.send_to_node(@graph_id, node_id, {:set_property, "pid", 7})
    assert :ok = NodeRouter.send_to_node(@graph_id, node_id, {:add_label, "Process"})

    assert :ok =
             NodeRouter.send_to_node(
               @graph_id,
               node_id,
               {:add_half_edge, {:incoming, "EVENT", other_node_id}}
             )

    assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)

    node_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert node_snapshot.properties == %{"pid" => 7}
    assert MapSet.to_list(node_snapshot.labels) == ["Process"]
    assert MapSet.to_list(node_snapshot.half_edges) == [{:incoming, "EVENT", other_node_id}]
    assert 0 == InFlightCounter.read(@graph_id)
  end

  test "an unrecognized protocol message logs a warning and releases its in-flight count" do
    node_id = unique_node_id("unknown-message")

    log =
      capture_log(fn ->
        assert :ok = NodeRouter.send_to_node(@graph_id, node_id, :not_a_write_operation)
        assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
      end)

    assert log =~ "[warning]"
    assert log =~ NodeId.to_string(node_id)
    assert log =~ "ignored unsupported message"
    assert log =~ inspect(:not_a_write_operation)
    assert 0 == InFlightCounter.read(@graph_id)
  end

  test "an unrecognized write operation logs a warning and releases its in-flight count" do
    node_id = unique_node_id("unknown-write-operation")

    log =
      capture_log(fn ->
        assert :ok =
                 NodeRouter.apply_write_operations(@graph_id, node_id, [
                   :also_not_a_write_operation
                 ])
      end)

    assert log =~ "[warning]"
    assert log =~ NodeId.to_string(node_id)
    assert log =~ "ignored unsupported message"
    assert log =~ inspect(:also_not_a_write_operation)
    assert 0 == InFlightCounter.read(@graph_id)
  end

  test "a neighbor answer for an unregistered standing query is ignored" do
    node_id = unique_node_id("unknown-query-answer")
    neighbor_id = unique_node_id("unknown-query-neighbor")

    assert :ok =
             NodeRouter.send_to_node(
               @graph_id,
               node_id,
               {:subpattern_answer_changed, "missing-query", "missing-subpattern", neighbor_id,
                true}
             )

    assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)

    node_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert node_snapshot.node_id == node_id
    assert node_snapshot.standing_query_states == %{}
  end

  defp unique_node_id(prefix),
    do: NodeId.from_values([prefix, System.unique_integer([:positive])])
end
