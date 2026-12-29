defmodule StreamingGraph.HalfEdgeIntegrationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.HalfEdge
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.NodeState
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph
  alias StreamingGraph.WriteOperations

  @graph_id PrivateGraph.unique_id("half-edge-integration-test")

  @property_runs 15
  @node_count 4
  @edge_types ["EVENT", "NEXT"]

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  # The three tests below deliberately cover the ASYNC delivery path: each edge
  # is delivered as two raw `{:add_half_edge, _}` casts through send_to_node/2
  # (the exact shape a propagated delivery takes), tracked by InFlightCounter
  # and settled with wait_for_quiescence. They keep that coverage after the
  # #169 removal of NodeRouter.create_edge/3. Seeding-only call sites use
  # the synchronous NodeRouter.apply_edge/3 instead.

  test "delivered half-edge casts write reciprocal halves to both endpoints" do
    source_id = fresh_node_id("source")
    target_id = fresh_node_id("target")

    forward_half_edge = {:outgoing, "EVENT", target_id}
    :ok = NodeRouter.send_to_node(@graph_id, source_id, {:add_half_edge, forward_half_edge})

    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        target_id,
        {:add_half_edge, HalfEdge.counterpart(forward_half_edge, source_id)}
      )

    assert :ok = Testing.wait_for_quiescence(@graph_id, 2_000)
    assert 0 == InFlightCounter.read(@graph_id)

    source_snapshot = NodeRouter.get_node_snapshot(@graph_id, source_id)
    target_snapshot = NodeRouter.get_node_snapshot(@graph_id, target_id)

    assert MapSet.equal?(
             source_snapshot.half_edges,
             MapSet.new([{:outgoing, "EVENT", target_id}])
           )

    assert MapSet.equal?(
             target_snapshot.half_edges,
             MapSet.new([{:incoming, "EVENT", source_id}])
           )
  end

  test "replaying delivered half-edge casts leaves both endpoint states unchanged" do
    source_id = fresh_node_id("duplicate-source")
    target_id = fresh_node_id("duplicate-target")

    forward_half_edge = {:outgoing, "EVENT", target_id}
    :ok = NodeRouter.send_to_node(@graph_id, source_id, {:add_half_edge, forward_half_edge})

    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        target_id,
        {:add_half_edge, HalfEdge.counterpart(forward_half_edge, source_id)}
      )

    assert :ok = Testing.wait_for_quiescence(@graph_id, 2_000)

    first_source_snapshot = NodeRouter.get_node_snapshot(@graph_id, source_id)
    first_target_snapshot = NodeRouter.get_node_snapshot(@graph_id, target_id)

    :ok = NodeRouter.send_to_node(@graph_id, source_id, {:add_half_edge, forward_half_edge})

    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        target_id,
        {:add_half_edge, HalfEdge.counterpart(forward_half_edge, source_id)}
      )

    :ok = NodeRouter.send_to_node(@graph_id, source_id, {:add_half_edge, forward_half_edge})

    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        target_id,
        {:add_half_edge, HalfEdge.counterpart(forward_half_edge, source_id)}
      )

    assert :ok = Testing.wait_for_quiescence(@graph_id, 2_000)

    assert NodeRouter.get_node_snapshot(@graph_id, source_id) == first_source_snapshot
    assert NodeRouter.get_node_snapshot(@graph_id, target_id) == first_target_snapshot
    assert 0 == InFlightCounter.read(@graph_id)
  end

  property "concurrent shuffled and duplicate edge deliveries converge" do
    check all(
            edges <- StreamData.list_of(edge_spec_generator(), min_length: 1, max_length: 8),
            shuffled_edges <- StreamData.shuffle(edges),
            duplicates <- StreamData.list_of(StreamData.member_of(edges), max_length: 10),
            max_runs: @property_runs
          ) do
      delivery_order = shuffled_edges ++ duplicates
      node_ids = property_node_ids()

      delivery_order
      |> Task.async_stream(
        fn {source_index, edge_type, target_index} ->
          source_id = Enum.at(node_ids, source_index)
          target_id = Enum.at(node_ids, target_index)
          forward_half_edge = {:outgoing, edge_type, target_id}

          NodeRouter.send_to_node(@graph_id, source_id, {:add_half_edge, forward_half_edge})

          NodeRouter.send_to_node(
            @graph_id,
            target_id,
            {:add_half_edge, HalfEdge.counterpart(forward_half_edge, source_id)}
          )
        end,
        max_concurrency: 4,
        timeout: 5_000
      )
      |> Enum.each(fn result -> assert {:ok, :ok} = result end)

      assert :ok = Testing.wait_for_quiescence(@graph_id, 2_000)
      assert 0 == InFlightCounter.read(@graph_id)

      expected_half_edges = expected_half_edges(node_ids, edges)

      Enum.each(node_ids, fn node_id ->
        node_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

        assert MapSet.equal?(node_snapshot.half_edges, Map.get(expected_half_edges, node_id))
      end)
    end
  end

  property "apply_write_operations applies a duplicated, shuffled batch before returning" do
    check all(
            operations <-
              StreamData.list_of(write_operation_generator(), min_length: 1, max_length: 8),
            shuffled_operations <- StreamData.shuffle(operations),
            duplicates <- StreamData.list_of(StreamData.member_of(operations), max_length: 6),
            max_runs: @property_runs
          ) do
      node_id = fresh_node_id("write-batch")
      batch = shuffled_operations ++ duplicates

      assert :ok = NodeRouter.apply_write_operations(@graph_id, node_id, batch)
      assert 0 == InFlightCounter.read(@graph_id)

      expected_state =
        Enum.reduce(operations, %NodeState{node_id: node_id}, fn operation, current_state ->
          case WriteOperations.apply_write_operation(current_state, operation) do
            {:changed, updated_state} -> updated_state
            :unchanged -> current_state
          end
        end)

      snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)
      assert snapshot.node_id == expected_state.node_id
      assert snapshot.properties == expected_state.properties
      assert snapshot.labels == expected_state.labels
      assert snapshot.half_edges == expected_state.half_edges
    end
  end

  defp fresh_node_id(label),
    do: NodeId.from_values(["half-edge-integration", label, System.unique_integer([:positive])])

  defp edge_spec_generator do
    StreamData.tuple({
      StreamData.integer(0..(@node_count - 1)),
      StreamData.member_of(@edge_types),
      StreamData.integer(0..(@node_count - 1))
    })
  end

  defp property_node_ids do
    run_token = System.unique_integer([:positive])

    for index <- 0..(@node_count - 1) do
      NodeId.from_values(["half-edge-property", run_token, index])
    end
  end

  defp expected_half_edges(node_ids, edges) do
    initial = Map.new(node_ids, fn node_id -> {node_id, MapSet.new()} end)

    Enum.reduce(edges, initial, fn {source_index, edge_type, target_index}, expected ->
      source_id = Enum.at(node_ids, source_index)
      target_id = Enum.at(node_ids, target_index)

      expected
      |> Map.update!(source_id, &MapSet.put(&1, {:outgoing, edge_type, target_id}))
      |> Map.update!(target_id, &MapSet.put(&1, {:incoming, edge_type, source_id}))
    end)
  end

  defp write_operation_generator do
    neighbor_id = NodeId.from_values(["write-batch-neighbor"])

    StreamData.member_of([
      {:set_property, "pid", 42},
      {:set_property, "object", "/tmp/report.txt"},
      {:add_label, "Process"},
      {:add_label, "EndpointEvent"},
      {:add_half_edge, {:outgoing, "EVENT", neighbor_id}},
      {:add_half_edge, {:incoming, "NEXT", neighbor_id}}
    ])
  end
end
