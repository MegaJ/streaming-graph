defmodule StreamingGraph.NodeRouterTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("node-router-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "sending to a node starts it lazily and applies the write" do
    node_id = unique_node_id("lazy-start")

    assert [] == :ets.lookup(node_table(), node_id)
    assert :ok = NodeRouter.send_to_node(@graph_id, node_id, {:add_label, "Process"})
    assert [{^node_id, _node_pid}] = :ets.lookup(node_table(), node_id)

    node_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert node_snapshot.node_id == node_id
    assert MapSet.to_list(node_snapshot.labels) == ["Process"]
    assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
    assert 0 == InFlightCounter.read(@graph_id)
  end

  test "get_node_snapshot starts an otherwise unaddressed node" do
    node_id = unique_node_id("snapshot-start")

    assert [] == :ets.lookup(node_table(), node_id)
    node_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert node_snapshot.node_id == node_id
    assert node_snapshot.properties == %{}
    assert MapSet.to_list(node_snapshot.labels) == []
    assert [{^node_id, _node_pid}] = :ets.lookup(node_table(), node_id)
  end

  test "replaying writes leaves the same snapshot" do
    node_id = unique_node_id("idempotent-casts")
    other_node_id = NodeId.from_values(["idempotent-neighbor"])

    operations = [
      {:set_property, "pid", 42},
      {:add_label, "Process"},
      {:add_half_edge, {:outgoing, "EVENT", other_node_id}}
    ]

    Enum.each(operations, &NodeRouter.send_to_node(@graph_id, node_id, &1))
    assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
    first_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)
    assert [{^node_id, node_pid}] = :ets.lookup(node_table(), node_id)

    Enum.each(operations, &NodeRouter.send_to_node(@graph_id, node_id, &1))
    assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
    second_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)
    assert [{^node_id, ^node_pid}] = :ets.lookup(node_table(), node_id)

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
        fn index ->
          NodeRouter.send_to_node(@graph_id, node_id, {:set_property, "key-#{index}", index})
        end,
        max_concurrency: key_count,
        timeout: 5_000
      )
      |> Enum.to_list()

    assert Enum.all?(results, &match?({:ok, :ok}, &1))
    assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
    assert [{^node_id, _node_pid}] = :ets.lookup(node_table(), node_id)

    node_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert map_size(node_snapshot.properties) == key_count

    assert Enum.all?(1..key_count, fn index ->
             Map.get(node_snapshot.properties, "key-#{index}") == index
           end)
  end

  test "two graphs hold the same node id with independent state" do
    graph_id = "node-router-test-#{System.unique_integer([:positive])}"
    {:ok, registry_pid} = StreamingGraph.NodeRegistry.start_link(graph_id)
    Process.unlink(registry_pid)

    {:ok, supervisor_pid} = StreamingGraph.NodeSupervisor.start_link(graph_id)
    Process.unlink(supervisor_pid)

    {:ok, counter_pid} = InFlightCounter.start_link(graph_id)
    Process.unlink(counter_pid)

    {:ok, sq_registry_pid} = StreamingGraph.StandingQuery.Registry.start_link(graph_id)
    Process.unlink(sq_registry_pid)

    on_exit(fn ->
      for pid <- [sq_registry_pid, counter_pid, supervisor_pid, registry_pid],
          Process.alive?(pid) do
        try do
          GenServer.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    node_id = unique_node_id("two-graphs")

    :ok =
      NodeRouter.apply_write_operations(@graph_id, node_id, [
        {:set_property, "graph", "baseline"}
      ])

    :ok =
      NodeRouter.apply_write_operations(graph_id, node_id, [
        {:set_property, "graph", "private"}
      ])

    assert %{properties: %{"graph" => "baseline"}} =
             NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert %{properties: %{"graph" => "private"}} =
             NodeRouter.get_node_snapshot(graph_id, node_id)

    assert [{^node_id, _}] = :ets.lookup(node_table(), node_id)
    assert [{^node_id, _}] = :ets.lookup(Graphs.fetch_component(graph_id, :node_table), node_id)
  end

  describe "apply_edge" do
    test "delivers both half-edges synchronously" do
      source_id = unique_node_id("edge-source")
      target_id = unique_node_id("edge-target")

      # No quiescence wait: the :ok must mean both endpoints already applied
      # their half-edge.
      assert :ok = NodeRouter.apply_edge(@graph_id, {source_id, "EVENT", target_id})

      source_snapshot = NodeRouter.get_node_snapshot(@graph_id, source_id)
      target_snapshot = NodeRouter.get_node_snapshot(@graph_id, target_id)

      assert MapSet.to_list(source_snapshot.half_edges) == [{:outgoing, "EVENT", target_id}]
      assert MapSet.to_list(target_snapshot.half_edges) == [{:incoming, "EVENT", source_id}]
    end

    test "creating the same edge again is unchanged" do
      source_id = unique_node_id("edge-replay-source")
      target_id = unique_node_id("edge-replay-target")

      assert :ok = NodeRouter.apply_edge(@graph_id, {source_id, "EVENT", target_id})
      first_source = NodeRouter.get_node_snapshot(@graph_id, source_id)

      assert :ok = NodeRouter.apply_edge(@graph_id, {source_id, "EVENT", target_id})

      assert NodeRouter.get_node_snapshot(@graph_id, source_id) == first_source

      assert MapSet.to_list(NodeRouter.get_node_snapshot(@graph_id, target_id).half_edges) ==
               [{:incoming, "EVENT", source_id}]
    end

    test "an edge counts as in flight until both half-edges are applied" do
      source_id = unique_node_id("edge-quiescence-source")
      target_id = unique_node_id("edge-quiescence-target")

      assert :ok = NodeRouter.apply_edge(@graph_id, {source_id, "NET_TRAFFIC", target_id})
      assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
      assert 0 == InFlightCounter.read(@graph_id)
    end
  end

  defp node_table do
    Graphs.fetch_component(@graph_id, :node_table)
  end

  defp unique_node_id(prefix),
    do: NodeId.from_values([prefix, System.unique_integer([:positive])])
end
