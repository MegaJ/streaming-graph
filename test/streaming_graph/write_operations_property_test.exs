defmodule StreamingGraph.WriteOperationsPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeState
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.Testing.NodeIdGenerators
  alias StreamingGraph.WriteOperations

  @runs 25
  @property_values_by_key %{
    "alpha" => 1,
    "beta" => "two",
    "gamma" => [true, nil]
  }
  @labels ["Process", "EndpointEvent", "NetworkTraffic"]
  @half_edge_shapes [
    {:outgoing, "EVENT"},
    {:incoming, "EVENT"},
    {:outgoing, "NEXT"},
    {:incoming, "NEXT"}
  ]

  test "set_property changes state on the first write and is idempotent afterwards" do
    node_state = initial_state()

    assert {:changed, after_first_write} =
             WriteOperations.apply_write_operation(node_state, {:set_property, "alpha", 7})

    assert after_first_write.properties == %{"alpha" => 7}
    assert node_state.properties == %{}

    assert WriteOperations.apply_write_operation(after_first_write, {:set_property, "alpha", 7}) ==
             :unchanged

    assert {:changed, after_overwrite} =
             WriteOperations.apply_write_operation(after_first_write, {:set_property, "alpha", 8})

    assert after_overwrite.properties == %{"alpha" => 8}
  end

  test "add_label changes state once and ignores a repeated label" do
    node_state = initial_state()

    assert {:changed, after_add} =
             WriteOperations.apply_write_operation(node_state, {:add_label, "Process"})

    assert MapSet.to_list(after_add.labels) == ["Process"]
    assert MapSet.to_list(node_state.labels) == []
    assert WriteOperations.apply_write_operation(after_add, {:add_label, "Process"}) == :unchanged
  end

  test "add_half_edge records the exact direction, type, and neighbor once" do
    node_state = initial_state()
    other_node_id = NodeId.from_values(["neighbor"])
    operation = {:add_half_edge, {:outgoing, "EVENT", other_node_id}}

    assert {:changed, after_add} = WriteOperations.apply_write_operation(node_state, operation)

    assert MapSet.to_list(after_add.half_edges) == [{:outgoing, "EVENT", other_node_id}]
    assert MapSet.to_list(node_state.half_edges) == []
    assert WriteOperations.apply_write_operation(after_add, operation) == :unchanged
  end

  test "a write leaves the other fields of the state untouched" do
    node_id = NodeId.from_values(["original"])
    existing_half_edge = {:incoming, "EVENT", NodeId.from_values(["existing-neighbor"])}

    node_state = %NodeState{
      node_id: node_id,
      properties: %{"alpha" => 1},
      labels: MapSet.new(["Process"]),
      half_edges: MapSet.new([existing_half_edge]),
      standing_query_states: %{
        %SubpatternReference{standing_query_id: "query-1", subpattern_id: "root"} =>
          :placeholder_state
      }
    }

    assert {:changed, updated} =
             WriteOperations.apply_write_operation(node_state, {:set_property, "beta", 2})

    assert updated.node_id == node_id
    assert updated.properties == %{"alpha" => 1, "beta" => 2}
    assert MapSet.to_list(updated.labels) == ["Process"]
    assert MapSet.to_list(updated.half_edges) == [existing_half_edge]
    assert updated.standing_query_states == node_state.standing_query_states
  end

  test "unsupported operations and atom keys are rejected" do
    assert_raise FunctionClauseError, fn ->
      WriteOperations.apply_write_operation(initial_state(), unsupported_operation())
    end

    assert_raise FunctionClauseError, fn ->
      WriteOperations.apply_write_operation(initial_state(), atom_key_operation())
    end

    assert_raise FunctionClauseError, fn ->
      WriteOperations.apply_write_operation(initial_state(), atom_label_operation())
    end
  end

  property "applying any generated operation twice is idempotent" do
    check all({node_state, operation} <- state_and_operation(), max_runs: @runs) do
      assert {:changed, after_first_write} =
               WriteOperations.apply_write_operation(node_state, operation)

      assert WriteOperations.apply_write_operation(after_first_write, operation) == :unchanged
    end
  end

  property "any permutation of a write batch converges to the same state" do
    check all(
            {node_state, operations} <- write_batch(),
            permutation <- StreamData.shuffle(operations),
            max_runs: @runs
          ) do
      assert apply_operations(node_state, permutation) == apply_operations(node_state, operations)
    end
  end

  property "duplicated and permuted writes converge to the same state" do
    check all(
            {node_state, operations} <- write_batch(),
            permutation <- StreamData.shuffle(operations),
            duplicates <- StreamData.list_of(StreamData.member_of(operations), max_length: 10),
            max_runs: @runs
          ) do
      assert apply_operations(node_state, permutation ++ duplicates) ==
               apply_operations(node_state, operations)
    end
  end

  defp initial_state do
    %NodeState{node_id: NodeId.from_values(["unit-test-node"])}
  end

  # Building unsupported operations through List.to_tuple/1 keeps the type
  # checker from narrowing them to the three supported operation shapes.
  defp unsupported_operation, do: List.to_tuple([:remove_label, "Process"])
  defp atom_key_operation, do: List.to_tuple([:set_property, :alpha, 1])
  defp atom_label_operation, do: List.to_tuple([:add_label, :Process])

  defp initial_state_generator do
    NodeIdGenerators.values()
    |> StreamData.map(fn values -> %NodeState{node_id: NodeId.from_values(values)} end)
  end

  defp state_and_operation do
    StreamData.bind(initial_state_generator(), fn node_state ->
      StreamData.map(write_operation(), fn operation -> {node_state, operation} end)
    end)
  end

  defp write_batch do
    StreamData.bind(initial_state_generator(), fn node_state ->
      operations = StreamData.list_of(write_operation(), min_length: 1, max_length: 8)
      StreamData.map(operations, fn generated -> {node_state, generated} end)
    end)
  end

  defp write_operation do
    StreamData.one_of([
      set_property_operation(),
      add_label_operation(),
      add_half_edge_operation()
    ])
  end

  defp set_property_operation do
    @property_values_by_key
    |> Map.keys()
    |> StreamData.member_of()
    |> StreamData.map(fn property_key ->
      {:set_property, property_key, Map.fetch!(@property_values_by_key, property_key)}
    end)
  end

  defp add_label_operation do
    @labels
    |> StreamData.member_of()
    |> StreamData.map(fn label -> {:add_label, label} end)
  end

  defp add_half_edge_operation do
    StreamData.bind(StreamData.member_of(@half_edge_shapes), fn {direction, edge_type} ->
      StreamData.map(other_node_id(), fn other_node ->
        {:add_half_edge, {direction, edge_type, other_node}}
      end)
    end)
  end

  defp other_node_id do
    NodeIdGenerators.values()
    |> StreamData.map(&NodeId.from_values/1)
  end

  defp apply_operations(node_state, operations) do
    Enum.reduce(operations, node_state, fn operation, current_state ->
      case WriteOperations.apply_write_operation(current_state, operation) do
        {:changed, next_state} -> next_state
        :unchanged -> current_state
      end
    end)
  end
end
