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

  describe "binary operation lowering" do
    test "lowers AND over parsed WHERE expressions" do
      assert {:ok,
              %Expression.Binary{
                operator: :and,
                left: %Expression.Binary{operator: :eq},
                right: %Expression.Binary{operator: :eq}
              }} =
               lower_where_expression(~s|MATCH (n) WHERE n.a = "x" AND n.b = "y" RETURN n|)
    end

    test "lowers OR" do
      assert lower_where_expression(~s|MATCH (n) WHERE n.a = "p" OR n.b = "q" RETURN n|) ==
               {:ok,
                %Expression.Binary{
                  operator: :or,
                  left: %Expression.Binary{
                    operator: :eq,
                    left: %Expression.Property{
                      base: %Expression.Variable{name: "n"},
                      key: "a"
                    },
                    right: %Expression.Literal{value: "p"}
                  },
                  right: %Expression.Binary{
                    operator: :eq,
                    left: %Expression.Property{
                      base: %Expression.Variable{name: "n"},
                      key: "b"
                    },
                    right: %Expression.Literal{value: "q"}
                  }
                }}
    end

    test "lowers XOR" do
      assert DecypherExpression.lower(%{
               "BinaryOp" => %{
                 "op" => "Xor",
                 "lhs" => %{"Variable" => %{"name" => %{"name" => "n"}}},
                 "rhs" => %{"Literal" => %{"Boolean" => %{"value" => true}}}
               }
             }) ==
               {:ok,
                %Expression.Binary{
                  operator: :xor,
                  left: %Expression.Variable{name: "n"},
                  right: %Expression.Literal{value: true}
                }}
    end

    test "lowers string and number addition" do
      assert DecypherExpression.lower(%{
               "BinaryOp" => %{
                 "op" => "Add",
                 "lhs" => %{"Literal" => %{"String" => %{"value" => "a"}}},
                 "rhs" => %{"Literal" => %{"String" => %{"value" => "b"}}}
               }
             }) ==
               {:ok,
                %Expression.Binary{
                  operator: :add,
                  left: %Expression.Literal{value: "a"},
                  right: %Expression.Literal{value: "b"}
                }}
    end

    test "lowers the six comparison operators" do
      comparison_queries = [
        {~s|MATCH (n) WHERE n.x = "a" RETURN n|, :eq},
        {~s|MATCH (n) WHERE n.x <> "a" RETURN n|, :neq},
        {~s|MATCH (n) WHERE n.x < n.limit RETURN n|, :lt},
        {~s|MATCH (n) WHERE n.x <= n.limit RETURN n|, :lte},
        {~s|MATCH (n) WHERE n.x > n.limit RETURN n|, :gt},
        {~s|MATCH (n) WHERE n.x >= n.limit RETURN n|, :gte}
      ]

      for {query_text, operator} <- comparison_queries do
        assert {:ok, %Expression.Binary{operator: ^operator}} = lower_where_expression(query_text)
      end
    end

    test "rejects a chained comparison with kind :unsupported" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_where_expression("MATCH (n), (m) WHERE n.a < m.b < n.c RETURN n")

      assert message =~ "chained comparison"
    end

    test "rejects other arithmetic with kind :unsupported" do
      other_arithmetic = [
        %{"op" => "Subtract", "lhs" => literal(2), "rhs" => literal(1)},
        %{"op" => "Multiply", "lhs" => literal(2), "rhs" => literal(3)},
        %{"op" => "Divide", "lhs" => literal(2), "rhs" => literal(3)},
        %{"op" => "Power", "lhs" => literal(2), "rhs" => literal(3)}
      ]

      for binary_operation <- other_arithmetic do
        assert {:error, %Error{kind: :unsupported}} =
                 DecypherExpression.lower(%{"BinaryOp" => binary_operation})
      end
    end

    test "rejects STARTS WITH, ENDS WITH, CONTAINS, and =~ with kind :unsupported" do
      for query_text <- [
            ~s|MATCH (n) WHERE n.x STARTS WITH "a" RETURN n|,
            ~s|MATCH (n) WHERE n.x ENDS WITH "a" RETURN n|,
            ~s|MATCH (n) WHERE n.x CONTAINS "a" RETURN n|,
            ~s|MATCH (n) WHERE n.x =~ "a.*" RETURN n|
          ] do
        assert {:error, %Error{kind: :unsupported}} = lower_where_expression(query_text)
      end
    end
  end

  describe "unary and null-check lowering" do
    test "lowers NOT over a property lookup" do
      assert lower_where_expression("MATCH (n) WHERE NOT n.flag RETURN n") ==
               {:ok,
                %Expression.Not{
                  operand: %Expression.Property{
                    base: %Expression.Variable{name: "n"},
                    key: "flag"
                  }
                }}
    end

    test "lowers NOT over a comparison" do
      assert lower_where_expression(~s|MATCH (n) WHERE NOT n.x = "a" RETURN n|) ==
               {:ok,
                %Expression.Not{
                  operand: %Expression.Binary{
                    operator: :eq,
                    left: %Expression.Property{
                      base: %Expression.Variable{name: "n"},
                      key: "x"
                    },
                    right: %Expression.Literal{value: "a"}
                  }
                }}
    end

    test "lowers IS NULL" do
      assert lower_where_expression("MATCH (n) WHERE n.x IS NULL RETURN n") ==
               {:ok,
                %Expression.IsNull{
                  operand: %Expression.Property{
                    base: %Expression.Variable{name: "n"},
                    key: "x"
                  },
                  negated: false
                }}
    end

    test "lowers IS NOT NULL" do
      assert lower_where_expression("MATCH (n) WHERE n.x IS NOT NULL RETURN n") ==
               {:ok,
                %Expression.IsNull{
                  operand: %Expression.Property{
                    base: %Expression.Variable{name: "n"},
                    key: "x"
                  },
                  negated: true
                }}
    end

    test "rejects a unary negation with kind :unsupported" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_where_expression("MATCH (n) WHERE n.x = -3 RETURN n")

      assert message =~ "Negate"
    end

    test "rejects a pattern expression with kind :unsupported" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_where_expression("MATCH (n) WHERE (n)-[:R]->() RETURN n")

      assert message =~ "pattern expression"
    end

    test "rejects an unknown AST kind with kind :unsupported" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherExpression.lower(%{"Mystery" => %{"payload" => 1}})
    end
  end

  describe "tier-0 ingest and enrichment query expressions" do
    @tier0_fixture_names [
      "tier0_ingest_endpoint_event",
      "tier0_ingest_network_event",
      "tier0_enrichment_query"
    ]

    @expression_structs [
      Expression.Literal,
      Expression.Parameter,
      Expression.Variable,
      Expression.Property,
      Expression.Function,
      Expression.Binary,
      Expression.Not,
      Expression.IsNull
    ]

    for fixture_name <- @tier0_fixture_names do
      test "every WHERE and WITH expression of #{fixture_name} lowers successfully" do
        lowered_expressions = lower_fixture_expressions(unquote(fixture_name))

        assert lowered_expressions != []

        assert Enum.all?(lowered_expressions, fn
                 {:ok, expression} ->
                   is_struct(expression) and expression.__struct__ in @expression_structs

                 _ ->
                   false
               end)
      end
    end

    test "the enrichment query lowers its WHERE conjunct and every WITH item" do
      assert [
               {:ok, %Expression.Binary{operator: :and}},
               {:ok, %Expression.Variable{name: "file"}},
               {:ok, %Expression.Variable{name: "process"}},
               {:ok, %Expression.Variable{name: "destination"}},
               {:ok, %Expression.Binary{operator: :add}}
             ] = lower_fixture_expressions("tier0_enrichment_query")
    end
  end

  # Lowers the WHERE expression of every MATCH clause and the expression of
  # every WITH item in one fixture's AST, in query order.
  defp lower_fixture_expressions(fixture_name) do
    fixture_name
    |> fixture_ast()
    |> Map.fetch!("statements")
    |> List.first()
    |> Map.fetch!("body")
    |> Map.fetch!("SingleQuery")
    |> Map.fetch!("kind")
    |> clause_expressions()
    |> Enum.map(&DecypherExpression.lower/1)
  end

  # Reads the AST embedded in one tier-0 fixture's port response JSON.
  defp fixture_ast(fixture_name) do
    "test/fixtures/cypher_ast_port/#{fixture_name}.json"
    |> File.read!()
    |> Jason.decode!()
    |> Map.fetch!("ast")
  end

  # Collects every WHERE expression and WITH item expression from a query's
  # SinglePart or MultiPart kind, in query order.
  defp clause_expressions(%{"SinglePart" => %{"clauses" => clauses}}),
    do: collect_match_where_expressions(clauses)

  defp clause_expressions(%{"MultiPart" => %{"parts" => parts, "final_part" => final_part}}) do
    Enum.flat_map(parts ++ List.wrap(final_part), fn
      part when is_map(part) ->
        collect_match_where_expressions(Map.get(part, "clauses", [])) ++
          collect_with_expressions(Map.get(part, "with"))

      _ ->
        []
    end)
  end

  # Returns the WHERE expression of every MATCH clause in a clause list.
  defp collect_match_where_expressions(clauses) do
    Enum.flat_map(clauses, fn
      %{"Reading" => %{"Match" => %{"where_clause" => where}}} when where != nil -> [where]
      _ -> []
    end)
  end

  # Returns the expression of every WITH item.
  defp collect_with_expressions(nil), do: []

  defp collect_with_expressions(%{"items" => items}) do
    Enum.map(items, &Map.fetch!(&1, "expression"))
  end

  # Parses a query and lowers the WHERE expression of its first MATCH clause.
  defp lower_where_expression(query_text) do
    {:ok, parsed} = DecypherPort.parse(query_text)
    parsed.ast |> match_where_expression() |> DecypherExpression.lower()
  end

  # Returns the WHERE expression AST of a query's first MATCH clause.
  defp match_where_expression(ast) do
    ast
    |> Map.fetch!("statements")
    |> List.first()
    |> Map.fetch!("body")
    |> Map.fetch!("SingleQuery")
    |> Map.fetch!("kind")
    |> match_where_from_kind()
  end

  # Reads the WHERE expression from a single-part query, or from the first part
  # of a multi-part query.
  defp match_where_from_kind(%{"SinglePart" => %{"clauses" => clauses}}),
    do: where_from_clauses(clauses)

  defp match_where_from_kind(%{"MultiPart" => %{"parts" => [part | _]}}),
    do: where_from_clauses(part["clauses"])

  # Returns the WHERE expression of the first MATCH clause that has one.
  defp where_from_clauses(clauses) do
    Enum.find_value(clauses, fn
      %{"Reading" => %{"Match" => %{"where_clause" => where}}} when where != nil -> where
      _ -> nil
    end)
  end

  # Builds an integer literal AST fragment for tests.
  defp literal(value), do: %{"Literal" => %{"Number" => %{"value" => %{"Integer" => value}}}}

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
