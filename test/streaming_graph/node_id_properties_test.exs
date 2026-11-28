defmodule StreamingGraph.NodeIdPropertiesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.NodeId
  alias StreamingGraph.Testing.NodeIdGenerators

  @runs 25
  @regression_runs 200
  @regression_seed 42

  property "from_values is deterministic for the same values" do
    check all(values <- NodeIdGenerators.values(), max_runs: @runs) do
      first = NodeId.from_values(values)

      assert byte_size(first) == 16
      assert NodeId.from_values(values) == first
    end
  end

  property "argument order changes the id" do
    check all(values <- order_sensitive_values(), max_runs: @runs) do
      refute NodeId.from_values(values) == NodeId.from_values(Enum.reverse(values))
    end
  end

  test "order_sensitive_values never generates palindromes" do
    palindromes =
      order_sensitive_values()
      |> StreamData.seeded(@regression_seed)
      |> Enum.take(@regression_runs)
      |> Enum.filter(&(&1 == Enum.reverse(&1)))

    assert palindromes == [], "generated palindromes: #{inspect(Enum.take(palindromes, 3))}"
  end

  property "integer, float, and string arguments with the same text produce different ids" do
    check all(values <- NodeIdGenerators.values(), max_runs: @runs) do
      ids =
        Enum.map([1, 1.0, "1"], fn typed_value ->
          NodeId.from_values([typed_value | tl(values)])
        end)

      assert Enum.uniq(ids) == ids
    end
  end

  property "map key order does not change the id" do
    check all(map <- maps_with_two_keys(), max_runs: @runs) do
      reordered = map |> Enum.to_list() |> Enum.reverse() |> Map.new()

      assert NodeId.from_values([map]) == NodeId.from_values([reordered])
    end
  end

  property "from_values rejects seventeen arguments" do
    check all(values <- NodeIdGenerators.values(), max_runs: @runs) do
      sixteen_values = values ++ List.duplicate(nil, 16 - length(values))

      assert byte_size(NodeId.from_values(sixteen_values)) == 16

      assert_raise ArgumentError, ~r/1 to 16/, fn ->
        NodeId.from_values(sixteen_values ++ [:seventeenth])
      end
    end
  end

  property "string form round trips generated ids" do
    check all(values <- NodeIdGenerators.values(), max_runs: @runs) do
      node_id = NodeId.from_values(values)

      assert NodeId.parse(NodeId.to_string(node_id)) == {:ok, node_id}
    end
  end

  defp order_sensitive_values do
    NodeIdGenerators.values()
    |> StreamData.map(fn
      [value] ->
        [value, distinct_from(value)]

      [first | _rest] = values ->
        if List.last(values) == first do
          List.replace_at(values, -1, distinct_from(first))
        else
          values
        end
    end)
  end

  defp maps_with_two_keys do
    NodeIdGenerators.values()
    |> StreamData.map(fn values ->
      case Enum.find(values, &is_map/1) do
        map when is_map(map) and map_size(map) > 1 ->
          map

        _map ->
          %{"first" => hd(values), "second" => distinct_from(hd(values))}
      end
    end)
  end

  defp distinct_from(nil), do: "distinct"
  defp distinct_from(_value), do: nil
end
