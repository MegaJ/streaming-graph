defmodule StreamingGraph.Cypher.Normalizer.Decypher.ExpressionTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.Cypher.Normalizer.Decypher.Expression, as: DecypherExpression
  alias StreamingGraph.Cypher.Parser.DecypherPort

  describe "scalar lowering" do
    test "lowers a string literal" do
      assert DecypherExpression.lower(%{"Literal" => %{"String" => %{"value" => "WRITE"}}}) ==
               {:ok, %Expression.Literal{value: "WRITE"}}
    end

    test "lowers an integer literal" do
      assert DecypherExpression.lower(%{
               "Literal" => %{"Number" => %{"value" => %{"Integer" => 42}}}
             }) == {:ok, %Expression.Literal{value: 42}}
    end

    test "lowers a float literal" do
      assert DecypherExpression.lower(%{
               "Literal" => %{"Number" => %{"value" => %{"Float" => 1.5}}}
             }) == {:ok, %Expression.Literal{value: 1.5}}
    end

    test "lowers a boolean literal" do
      assert DecypherExpression.lower(%{"Literal" => %{"Boolean" => %{"value" => true}}}) ==
               {:ok, %Expression.Literal{value: true}}
    end

    test "lowers a null literal" do
      assert DecypherExpression.lower(%{"Literal" => %{"Null" => %{}}}) ==
               {:ok, %Expression.Literal{value: nil}}
    end

    test "lowers a variable" do
      assert DecypherExpression.lower(%{"Variable" => %{"name" => %{"name" => "file"}}}) ==
               {:ok, %Expression.Variable{name: "file"}}
    end

    test "lowers a parameter" do
      assert DecypherExpression.lower(%{"Parameter" => %{"name" => %{"name" => "that"}}}) ==
               {:ok, %Expression.Parameter{name: "that"}}
    end

    test "lowers property access on a variable" do
      assert DecypherExpression.lower(%{
               "PropertyLookup" => %{
                 "base" => %{"Variable" => %{"name" => %{"name" => "write_event"}}},
                 "property" => %{"name" => %{"name" => "type"}}
               }
             }) ==
               {:ok,
                %Expression.Property{
                  base: %Expression.Variable{name: "write_event"},
                  key: "type"
                }}
    end

    test "lowers property access on a parameter" do
      assert DecypherExpression.lower(%{
               "PropertyLookup" => %{
                 "base" => %{"Parameter" => %{"name" => %{"name" => "that"}}},
                 "property" => %{"name" => %{"name" => "pid"}}
               }
             }) ==
               {:ok,
                %Expression.Property{
                  base: %Expression.Parameter{name: "that"},
                  key: "pid"
                }}
    end

    test "lowers chained property access on a parameter" do
      assert DecypherExpression.lower(%{
               "PropertyLookup" => %{
                 "base" => %{
                   "PropertyLookup" => %{
                     "base" => %{"Parameter" => %{"name" => %{"name" => "that"}}},
                     "property" => %{"name" => %{"name" => "a"}}
                   }
                 },
                 "property" => %{"name" => %{"name" => "b"}}
               }
             }) ==
               {:ok,
                %Expression.Property{
                  base: %Expression.Property{
                    base: %Expression.Parameter{name: "that"},
                    key: "a"
                  },
                  key: "b"
                }}
    end

    test "rejects a list literal with kind :unsupported" do
      assert {:error, %Error{kind: :unsupported}} =
               lower_return_expression("MATCH (n) RETURN [1, 2] AS values")
    end

    test "rejects a map literal with kind :unsupported" do
      assert {:error, %Error{kind: :unsupported}} =
               lower_return_expression("MATCH (n) RETURN {a: 1} AS mapping")
    end

    test "rejects a list comprehension with kind :unsupported" do
      assert {:error, %Error{kind: :unsupported}} =
               lower_return_expression("MATCH (n) RETURN [element IN n.list | element] AS values")
    end
  end

  describe "function call lowering" do
    test "lowers a function call over a variable" do
      assert DecypherExpression.lower(%{
               "FunctionCall" => %{
                 "name" => [%{"name" => "id"}],
                 "arguments" => [%{"Variable" => %{"name" => %{"name" => "file"}}}]
               }
             }) ==
               {:ok,
                %Expression.Function{
                  name: "id",
                  arguments: [%Expression.Variable{name: "file"}]
                }}
    end

    test "lowers a function call with several arguments" do
      assert DecypherExpression.lower(%{
               "FunctionCall" => %{
                 "name" => [%{"name" => "idFrom"}],
                 "arguments" => [
                   %{"Literal" => %{"String" => %{"value" => "process"}}},
                   %{
                     "PropertyLookup" => %{
                       "base" => %{"Parameter" => %{"name" => %{"name" => "that"}}},
                       "property" => %{"name" => %{"name" => "pid"}}
                     }
                   }
                 ]
               }
             }) ==
               {:ok,
                %Expression.Function{
                  name: "idFrom",
                  arguments: [
                    %Expression.Literal{value: "process"},
                    %Expression.Property{
                      base: %Expression.Parameter{name: "that"},
                      key: "pid"
                    }
                  ]
                }}
    end

    test "lowers a dotted function name into one name string" do
      assert {:ok, %Expression.Function{name: "text.urlencode", arguments: arguments}} =
               lower_return_expression(~s|MATCH (n) RETURN `text.urlencode`("x") AS encoded|)

      assert [%Expression.Literal{value: "x"}] = arguments
    end

    test "joins function name parts with dots" do
      assert DecypherExpression.lower(%{
               "FunctionCall" => %{
                 "name" => [%{"name" => "text"}, %{"name" => "urlencode"}],
                 "arguments" => [%{"Literal" => %{"String" => %{"value" => "x"}}}]
               }
             }) ==
               {:ok,
                %Expression.Function{
                  name: "text.urlencode",
                  arguments: [%Expression.Literal{value: "x"}]
                }}
    end

    test "rejects an aggregating function call with kind :unsupported" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_return_expression("MATCH (n) RETURN count(n) AS total")

      assert message =~ "aggregation"
    end

    test "rejects another aggregating function call with kind :unsupported" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherExpression.lower(%{
                 "FunctionCall" => %{
                   "name" => [%{"name" => "sum"}],
                   "arguments" => [%{"Variable" => %{"name" => %{"name" => "n"}}}]
                 }
               })
    end
  end

  # Parses a query and lowers the expression of one RETURN item.
  defp lower_return_expression(query_text, item_index \\ 0) do
    {:ok, parsed} = DecypherPort.parse(query_text)

    parsed.ast
    |> return_items()
    |> Enum.fetch!(item_index)
    |> Map.fetch!("expression")
    |> DecypherExpression.lower()
  end

  # Returns the RETURN item maps of a single-part query's RETURN clause.
  defp return_items(ast) do
    ast
    |> single_part_clauses_and_body()
    |> case do
      %{"body" => %{"Return" => %{"items" => items}}} -> items
    end
  end

  # Returns the clause list and trailing body map of a single-part query.
  defp single_part_clauses_and_body(ast) do
    ast
    |> Map.fetch!("statements")
    |> List.first()
    |> Map.fetch!("body")
    |> Map.fetch!("SingleQuery")
    |> Map.fetch!("kind")
    |> Map.fetch!("SinglePart")
  end
end
