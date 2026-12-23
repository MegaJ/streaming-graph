defmodule StreamingGraph.NodeRouterTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing

  test "sending to a node starts it lazily and applies the write" do
    node_id = unique_node_id("lazy-start")

    assert [] == NodeRegistry.lookup(StreamingGraph.default_graph_id(), node_id)
    assert :ok = NodeRouter.send_to_node(node_id, {:add_label, "Process"})
    assert [{_node_pid, nil}] = NodeRegistry.lookup(StreamingGraph.default_graph_id(), node_id)

    node_snapshot = NodeRouter.get_node_snapshot(node_id)

    assert node_snapshot.node_id == node_id
    assert MapSet.to_list(node_snapshot.labels) == ["Process"]
    assert :ok = Testing.wait_for_quiescence(1_000)
    assert 0 == InFlightCounter.read()
  end

  test "get_node_snapshot starts an otherwise unaddressed node" do
    node_id = unique_node_id("snapshot-start")

    assert [] == NodeRegistry.lookup(StreamingGraph.default_graph_id(), node_id)
    node_snapshot = NodeRouter.get_node_snapshot(node_id)

    assert node_snapshot.node_id == node_id
    assert node_snapshot.properties == %{}
    assert MapSet.to_list(node_snapshot.labels) == []
    assert [{_node_pid, nil}] = NodeRegistry.lookup(StreamingGraph.default_graph_id(), node_id)
  end

  test "replaying writes leaves the same snapshot" do
    node_id = unique_node_id("idempotent-casts")
    other_node_id = NodeId.from_values(["idempotent-neighbor"])

    operations = [
      {:set_property, "pid", 42},
      {:add_label, "Process"},
      {:add_half_edge, {:outgoing, "EVENT", other_node_id}}
    ]

    Enum.each(operations, &NodeRouter.send_to_node(node_id, &1))
    assert :ok = Testing.wait_for_quiescence(1_000)
    first_snapshot = NodeRouter.get_node_snapshot(node_id)
    assert [{node_pid, nil}] = NodeRegistry.lookup(StreamingGraph.default_graph_id(), node_id)

    Enum.each(operations, &NodeRouter.send_to_node(node_id, &1))
    assert :ok = Testing.wait_for_quiescence(1_000)
    second_snapshot = NodeRouter.get_node_snapshot(node_id)
    assert [{^node_pid, nil}] = NodeRegistry.lookup(StreamingGraph.default_graph_id(), node_id)

    assert second_snapshot == first_snapshot
    assert second_snapshot.properties == %{"pid" => 42}
    assert MapSet.to_list(second_snapshot.half_edges) == [{:outgoing, "EVENT", other_node_id}]
  end

  test "concurrent first messages start exactly one node and keep every write" do
    node_id = unique_node_id("start-race")
    key_count = 20

    results =
      1..key_count
      |> Task.async_stream(
        fn index -> NodeRouter.send_to_node(node_id, {:set_property, "key-#{index}", index}) end,
        max_concurrency: key_count,
        timeout: 5_000
      )
      |> Enum.to_list()

    assert Enum.all?(results, &match?({:ok, :ok}, &1))
    assert :ok = Testing.wait_for_quiescence(1_000)
    assert [{_node_pid, nil}] = NodeRegistry.lookup(StreamingGraph.default_graph_id(), node_id)

    node_snapshot = NodeRouter.get_node_snapshot(node_id)

    assert map_size(node_snapshot.properties) == key_count

    assert Enum.all?(1..key_count, fn index ->
             Map.get(node_snapshot.properties, "key-#{index}") == index
           end)
  end

  defp unique_node_id(prefix),
    do: NodeId.from_values([prefix, System.unique_integer([:positive])])
end
