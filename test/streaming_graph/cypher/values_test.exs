defmodule StreamingGraph.Cypher.ValuesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.Cypher.Values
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

  # The text form of a number or boolean, mirroring the Values implementation
  # contract (integers plainly, floats round-trip, booleans as keywords).
  defp text_form(value) when is_integer(value), do: Integer.to_string(value)
  defp text_form(value) when is_float(value), do: Float.to_string(value)
  defp text_form(true), do: "true"
  defp text_form(false), do: "false"
end
