defmodule StreamingGraph.Cypher.ValuesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.Cypher.Values
  alias StreamingGraph.NodeId
  alias StreamingGraph.Testing.CypherValueGenerators

  @runs 50

  describe "compare/2" do
    property "null propagates out of every ordering comparison" do
      check all(value <- CypherValueGenerators.value(), max_runs: @runs) do
        assert Values.compare(nil, value) == nil
        assert Values.compare(value, nil) == nil
      end
    end

    property "numbers order numerically, integers and floats interchangeable" do
      check all(
              left <- CypherValueGenerators.number(),
              right <- CypherValueGenerators.number(),
              max_runs: @runs
            ) do
        expected =
          cond do
            left < right -> :lt
            left > right -> :gt
            true -> :eq
          end

        assert Values.compare(left, right) == expected
      end
    end

    property "strings order lexicographically" do
      check all(
              left <- CypherValueGenerators.plain_string(),
              right <- CypherValueGenerators.plain_string(),
              max_runs: @runs
            ) do
        expected =
          cond do
            left < right -> :lt
            left > right -> :gt
            true -> :eq
          end

        assert Values.compare(left, right) == expected
      end
    end

    property "booleans order with false below true" do
      check all(left <- StreamData.boolean(), right <- StreamData.boolean(), max_runs: @runs) do
        expected =
          cond do
            left == right -> :eq
            left == false -> :lt
            true -> :gt
          end

        assert Values.compare(left, right) == expected
      end
    end

    property "values of different types never order" do
      check all(
              {left_category, left} <- CypherValueGenerators.tagged_value(),
              {right_category, right} <- CypherValueGenerators.tagged_value(),
              left_category != right_category,
              max_runs: @runs
            ) do
        assert Values.compare(left, right) == nil
      end
    end

    test "integer and float with the same numeric value order equal" do
      assert Values.compare(1, 1.0) == :eq
      assert Values.compare(2.5, 2.5) == :eq
      assert Values.compare(1, 2.5) == :lt
      assert Values.compare(1.5, 1) == :gt
    end

    test "two node ids never order" do
      left = StreamingGraph.NodeId.from_values(["a"])
      right = StreamingGraph.NodeId.from_values(["b"])

      assert Values.compare(left, right) == nil
      assert Values.compare(left, left) == nil
    end
  end

  describe "ordering comparisons" do
    test "lt, lte, gt, and gte answer from the three-way ordering" do
      assert Values.lt(1, 2) == true
      assert Values.lte(1, 2) == true
      assert Values.lte(2, 2) == true
      assert Values.gt(2, 1) == true
      assert Values.gte(2, 1) == true
      assert Values.gte(2, 2) == true
      assert Values.lt(2, 1) == false
      assert Values.gt(1, 2) == false
      assert Values.lte(3, 2) == false
      assert Values.gte(1, 2) == false
    end

    property "null propagates out of lt, lte, gt, and gte" do
      check all(value <- CypherValueGenerators.value(), max_runs: @runs) do
        assert Values.lt(nil, value) == nil
        assert Values.lt(value, nil) == nil
        assert Values.lte(nil, value) == nil
        assert Values.lte(value, nil) == nil
        assert Values.gt(nil, value) == nil
        assert Values.gt(value, nil) == nil
        assert Values.gte(nil, value) == nil
        assert Values.gte(value, nil) == nil
      end
    end

    property "mixed types yield null from lt, lte, gt, and gte" do
      check all(
              {left_category, left} <- CypherValueGenerators.tagged_value(),
              {right_category, right} <- CypherValueGenerators.tagged_value(),
              left_category != right_category,
              max_runs: @runs
            ) do
        assert Values.lt(left, right) == nil
        assert Values.lte(left, right) == nil
        assert Values.gt(left, right) == nil
        assert Values.gte(left, right) == nil
      end
    end
  end

  describe "add/2" do
    property "null propagates out of addition" do
      check all(value <- CypherValueGenerators.value(), max_runs: @runs) do
        assert Values.add(nil, value) == nil
        assert Values.add(value, nil) == nil
      end
    end

    property "numbers add numerically" do
      check all(
              left <- CypherValueGenerators.number(),
              right <- CypherValueGenerators.number(),
              max_runs: @runs
            ) do
        assert Values.add(left, right) == left + right
      end
    end

    property "strings concatenate" do
      check all(
              left <- CypherValueGenerators.plain_string(),
              right <- CypherValueGenerators.plain_string(),
              max_runs: @runs
            ) do
        assert Values.add(left, right) == left <> right
      end
    end

    property "a string concatenates the text form of a number or boolean, in either order" do
      check all(
              text <- CypherValueGenerators.plain_string(),
              operand <- StreamData.one_of([CypherValueGenerators.number(), StreamData.boolean()]),
              max_runs: @runs
            ) do
        operand_text = text_form(operand)

        assert Values.add(text, operand) == text <> operand_text
        assert Values.add(operand, text) == operand_text <> text
      end
    end

    property "anything else with a mismatched type does not add" do
      check all(
              {left_category, left} <- CypherValueGenerators.tagged_value(),
              {right_category, right} <- CypherValueGenerators.tagged_value(),
              left_category != right_category,
              max_runs: @runs
            ) do
        mismatch_adds_nil? =
          not (left_category == :string and right_category in [:number, :boolean]) and
            not (left_category in [:number, :boolean] and right_category == :string)

        if mismatch_adds_nil? do
          assert Values.add(left, right) == nil
        else
          assert is_binary(Values.add(left, right))
        end
      end
    end

    test "numbers add across integers and floats" do
      assert Values.add(1, 2) == 3
      assert Values.add(1, 2.5) == 3.5
      assert Values.add(1.5, 1.5) == 3.0
    end

    test "numbers and booleans use their text forms in string concatenation" do
      assert Values.add("count: ", 7) == "count: 7"
      assert Values.add(-4, " below") == "-4 below"
      assert Values.add("ratio ", 0.5) == "ratio 0.5"
      assert Values.add("enabled: ", true) == "enabled: true"
      assert Values.add(false, " flag") == "false flag"
    end

    test "two booleans, a boolean and a number, lists, and maps never add" do
      assert Values.add(true, false) == nil
      assert Values.add(1, true) == nil
      assert Values.add([1, 2], [3]) == nil
      assert Values.add(%{"a" => 1}, [3]) == nil
    end
  end

  describe "node-id equality" do
    test "same-type values compare structurally under equality" do
      assert Values.eq(1, 1) == true
      assert Values.eq(1, 2) == false
      assert Values.eq(1.0, 1) == true
      assert Values.eq(true, true) == true
      assert Values.eq(false, true) == false
      assert Values.eq([1, [2]], [1, [2]]) == true
      assert Values.eq([1], [2]) == false
      assert Values.eq(%{"a" => 1}, %{"a" => 1}) == true
      assert Values.eq(%{"a" => 1}, %{"a" => 2}) == false
    end

    property "a node id equals its own string form, in either operand order" do
      check all(node_id <- CypherValueGenerators.node_id(), max_runs: @runs) do
        string_form = NodeId.to_string(node_id)

        assert Values.eq(node_id, string_form) == true
        assert Values.eq(string_form, node_id) == true
        assert Values.neq(node_id, string_form) == false
        assert Values.neq(string_form, node_id) == false
      end
    end

    property "two node ids compare by bytes" do
      check all(
              left <- CypherValueGenerators.node_id(),
              right <- CypherValueGenerators.node_id(),
              max_runs: @runs
            ) do
        assert Values.eq(left, right) == (left == right)
        assert Values.neq(left, right) == (left != right)
        assert Values.lt(left, right) == nil
        assert Values.gt(left, right) == nil
      end
    end

    test "a node id and a string that is not a node id are simply not equal" do
      node_id = NodeId.from_values(["file"])

      assert Values.eq(node_id, "not a node id") == false
      assert Values.eq("not a node id", node_id) == false
      assert Values.neq(node_id, "not a node id") == true
    end

    test "node ids equal nothing outside their own representations" do
      node_id = NodeId.from_values(["file"])

      assert Values.eq(node_id, 1) == nil
      assert Values.eq(node_id, true) == nil
      assert Values.eq(node_id, [node_id]) == nil
      assert Values.eq(node_id, %{"id" => node_id}) == nil
      assert Values.neq(node_id, 1) == nil
    end

    property "plain strings still compare as strings under equality" do
      check all(
              left <- CypherValueGenerators.plain_string(),
              right <- CypherValueGenerators.plain_string(),
              max_runs: @runs
            ) do
        assert Values.eq(left, right) == (left == right)
        assert Values.neq(left, right) == (left != right)
      end
    end

    property "null propagates out of equality and inequality" do
      check all(value <- CypherValueGenerators.value(), max_runs: @runs) do
        assert Values.eq(nil, value) == nil
        assert Values.eq(value, nil) == nil
        assert Values.neq(nil, value) == nil
        assert Values.neq(value, nil) == nil
      end
    end
  end

  describe "three-valued logic" do
    @operand_values [true, false, nil]

    property "the three-valued truth table holds for and, or, xor, and not" do
      check all(
              left <- StreamData.member_of(@operand_values),
              right <- StreamData.member_of(@operand_values),
              max_runs: 100
            ) do
        assert Values.logical_and(left, right) == expected_and(left, right)
        assert Values.logical_or(left, right) == expected_or(left, right)
        assert Values.logical_xor(left, right) == expected_xor(left, right)
        assert Values.logical_not(left) == expected_not(left)
        assert Values.logical_not(right) == expected_not(right)
      end
    end

    property "and, or, and xor are commutative over every value" do
      check all(
              left <- CypherValueGenerators.value(),
              right <- CypherValueGenerators.value(),
              max_runs: @runs
            ) do
        assert Values.logical_and(left, right) == Values.logical_and(right, left)
        assert Values.logical_or(left, right) == Values.logical_or(right, left)
        assert Values.logical_xor(left, right) == Values.logical_xor(right, left)
      end
    end

    property "false dominates and, true dominates or, whatever the other operand" do
      check all(value <- CypherValueGenerators.value(), max_runs: @runs) do
        assert Values.logical_and(false, value) == false
        assert Values.logical_and(value, false) == false
        assert Values.logical_or(true, value) == true
        assert Values.logical_or(value, true) == true
      end
    end

    test "non-boolean operands count as unknown in the three-valued logic" do
      assert Values.logical_and(5, false) == false
      assert Values.logical_and(5, true) == nil
      assert Values.logical_or("text", true) == true
      assert Values.logical_or("text", false) == nil
      assert Values.logical_xor([1], true) == nil
      assert Values.logical_not("text") == nil
      assert Values.logical_not(0) == nil
      assert Values.logical_not(%{}) == nil
    end

    # The AND row of the three-valued truth table.
    defp expected_and(false, _right), do: false
    defp expected_and(_left, false), do: false
    defp expected_and(true, true), do: true
    defp expected_and(_left, _right), do: nil

    # The OR row of the three-valued truth table.
    defp expected_or(true, _right), do: true
    defp expected_or(_left, true), do: true
    defp expected_or(false, false), do: false
    defp expected_or(_left, _right), do: nil

    # The XOR row of the three-valued truth table: null propagates, two known
    # booleans differ exactly when the result is true.
    defp expected_xor(nil, _right), do: nil
    defp expected_xor(_left, nil), do: nil
    defp expected_xor(left, right), do: left != right

    # The NOT row of the three-valued truth table.
    defp expected_not(nil), do: nil
    defp expected_not(value), do: not value
  end

  # The text form of a number or boolean, mirroring the Values implementation
  # contract (integers plainly, floats round-trip, booleans as keywords).
  defp text_form(value) when is_integer(value), do: Integer.to_string(value)
  defp text_form(value) when is_float(value), do: Float.to_string(value)
  defp text_form(true), do: "true"
  defp text_form(false), do: "false"
end
