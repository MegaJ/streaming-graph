defmodule StreamingGraph.Cypher.ExpressionTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Expression

  describe "expression IR structs" do
    test "literal holds a string, number, boolean, or null value" do
      assert %Expression.Literal{value: "WRITE"}
      assert %Expression.Literal{value: 42}
      assert %Expression.Literal{value: 1.5}
      assert %Expression.Literal{value: true}
      assert %Expression.Literal{value: nil}
    end

    test "every expression struct has exactly its documented fields" do
      assert field_names(%Expression.Literal{}) == MapSet.new([:value])
      assert field_names(%Expression.Parameter{name: "that"}) == MapSet.new([:name])
      assert field_names(%Expression.Variable{name: "file"}) == MapSet.new([:name])

      assert field_names(%Expression.Property{
               base: %Expression.Parameter{name: "that"},
               key: "pid"
             }) == MapSet.new([:base, :key])

      assert field_names(%Expression.Function{
               name: "id",
               arguments: [%Expression.Variable{name: "file"}]
             }) == MapSet.new([:name, :arguments])

      assert field_names(%Expression.Binary{
               operator: :eq,
               left: %Expression.Variable{name: "file"},
               right: %Expression.Literal{value: "WRITE"}
             }) == MapSet.new([:operator, :left, :right])

      assert field_names(%Expression.Not{operand: %Expression.Variable{name: "file"}}) ==
               MapSet.new([:operand])

      assert field_names(%Expression.IsNull{
               operand: %Expression.Variable{name: "file"},
               negated: false
             }) == MapSet.new([:operand, :negated])
    end
  end

  # Returns the struct's field names as a set, so assertions do not depend on
  # map key order.
  defp field_names(struct), do: struct |> Map.from_struct() |> Map.keys() |> MapSet.new()
end
