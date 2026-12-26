defmodule StreamingGraph.NodeRouterTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing

  describe "public surface" do
    # Pins the #169 decision: NodeRouter exposes no asynchronous edge-creation
    # API. Edge creation goes through apply_edge/3; the raw `{:add_half_edge, _}`
    # cast protocol stays on send_to_node/2 for propagated delivery.
    test "exposes no asynchronous create_edge/3" do
      exports = NodeRouter.module_info(:exports)

      refute Keyword.has_key?(exports, :create_edge)
      assert Keyword.has_key?(exports, :apply_edge)
      assert Keyword.has_key?(exports, :send_to_node)
    end
  end

  test "sending to a node starts it lazily and applies the write" do
    node_id = unique_node_id("lazy-start")

    assert [] == Registry.lookup(NodeRegistry, node_id)
    assert :ok = NodeRouter.send_to_node(node_id, {:add_label, "Process"})
    assert [{_node_pid, nil}] = Registry.lookup(NodeRegistry, node_id)

    node_snapshot = NodeRouter.get_node_snapshot(node_id)

    assert node_snapshot.node_id == node_id
    assert MapSet.to_list(node_snapshot.labels) == ["Process"]
    assert :ok = Testing.wait_for_quiescence(1_000)
    assert 0 == InFlightCounter.read()
  end

  test "get_node_snapshot starts an otherwise unaddressed node" do
    node_id = unique_node_id("snapshot-start")

    assert [] == Registry.lookup(NodeRegistry, node_id)
    node_snapshot = NodeRouter.get_node_snapshot(node_id)

    assert node_snapshot.node_id == node_id
    assert node_snapshot.properties == %{}
    assert MapSet.to_list(node_snapshot.labels) == []
    assert [{_node_pid, nil}] = Registry.lookup(NodeRegistry, node_id)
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
    assert [{node_pid, nil}] = Registry.lookup(NodeRegistry, node_id)

    Enum.each(operations, &NodeRouter.send_to_node(node_id, &1))
    assert :ok = Testing.wait_for_quiescence(1_000)
    second_snapshot = NodeRouter.get_node_snapshot(node_id)
    assert [{^node_pid, nil}] = Registry.lookup(NodeRegistry, node_id)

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
    assert [{_node_pid, nil}] = Registry.lookup(NodeRegistry, node_id)

    node_snapshot = NodeRouter.get_node_snapshot(node_id)

    assert map_size(node_snapshot.properties) == key_count

    assert Enum.all?(1..key_count, fn index ->
             Map.get(node_snapshot.properties, "key-#{index}") == index
           end)
  end

  describe "apply_edge" do
    test "delivers both half-edges synchronously" do
      source_id = unique_node_id("edge-source")
      target_id = unique_node_id("edge-target")

      # No quiescence wait: the :ok must mean both endpoints already applied
      # their half-edge.
      assert :ok = NodeRouter.apply_edge(source_id, "EVENT", target_id)

      source_snapshot = NodeRouter.get_node_snapshot(source_id)
      target_snapshot = NodeRouter.get_node_snapshot(target_id)

      assert MapSet.to_list(source_snapshot.half_edges) == [{:outgoing, "EVENT", target_id}]
      assert MapSet.to_list(target_snapshot.half_edges) == [{:incoming, "EVENT", source_id}]
    end

    test "creating the same edge again is unchanged" do
      source_id = unique_node_id("edge-replay-source")
      target_id = unique_node_id("edge-replay-target")

      assert :ok = NodeRouter.apply_edge(source_id, "EVENT", target_id)
      first_source = NodeRouter.get_node_snapshot(source_id)

      assert :ok = NodeRouter.apply_edge(source_id, "EVENT", target_id)

      assert NodeRouter.get_node_snapshot(source_id) == first_source

      assert MapSet.to_list(NodeRouter.get_node_snapshot(target_id).half_edges) ==
               [{:incoming, "EVENT", source_id}]
    end

    test "an edge counts as in flight until both half-edges are applied" do
      source_id = unique_node_id("edge-quiescence-source")
      target_id = unique_node_id("edge-quiescence-target")

      assert :ok = NodeRouter.apply_edge(source_id, "NET_TRAFFIC", target_id)
      assert :ok = Testing.wait_for_quiescence(1_000)
      assert 0 == InFlightCounter.read()
    end
  end

  defp unique_node_id(prefix),
    do: NodeId.from_values([prefix, System.unique_integer([:positive])])
end
