defmodule StreamingGraph.Cypher.Normalizer.Decypher.OneShot.MalformedAstTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.Testing.DecypherFragments

  describe "malformed decypher AST rejection" do
    test "rejects an AST without statements" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(%{})
    end

    test "rejects a UNION body" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.normalize_hand_built(%{
                 "statements" => [%{"body" => %{"Union" => %{}}}]
               })

      assert message =~ "UNION"
    end

    test "rejects an unrecognized query body" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(%{
                 "statements" => [%{"body" => %{"Mystery" => %{}}}]
               })
    end

    test "rejects an unrecognized clause kind" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(clauses: [%{"Mystery" => %{}}], body: "None")
               )
    end

    test "rejects a MATCH clause without a pattern" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [%{"Reading" => %{"Match" => %{"optional" => false}}}],
                   body: "None"
                 )
               )
    end

    test "rejects a pattern part that is not a path" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [DecypherFragments.match_clause(pattern_parts: [%{"mystery" => 1}])],
                   body: "None"
                 )
               )
    end

    test "rejects a chain that is not a relationship chain" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [
                     DecypherFragments.match_clause(
                       path:
                         DecypherFragments.named_node("n")
                         |> DecypherFragments.path_with_chains([%{}])
                     )
                   ],
                   body: "None"
                 )
               )
    end

    test "rejects a non-static label" do
      node =
        DecypherFragments.named_node("n") |> Map.put("labels", [%{"Dynamic" => %{"name" => "X"}}])

      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [
                     DecypherFragments.match_clause(
                       path:
                         DecypherFragments.named_node("n")
                         |> DecypherFragments.path_with_chains([])
                         |> DecypherFragments.with_start(node)
                     )
                   ],
                   body: "None"
                 )
               )
    end

    test "rejects a MATCH clause without a where_clause key" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [
                     DecypherFragments.match_clause(
                       path:
                         DecypherFragments.named_node("n")
                         |> DecypherFragments.path_with_chains([])
                     )
                   ],
                   body: "None"
                 )
               )
    end

    test "rejects GROUP BY" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [],
                   body: %{
                     "Return" => %{
                       "items" => [DecypherFragments.return_variable_item("n")],
                       "group_by" => %{}
                     }
                   }
                 )
               )

      assert message =~ "GROUP BY"
    end

    test "rejects a RETURN item without an expression" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [],
                   body: %{"Return" => %{"items" => [%{"alias" => nil}]}}
                 )
               )
    end

    test "rejects a RETURN item with a malformed alias" do
      assert {:error, %Error{kind: :unsupported}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [],
                   body: %{
                     "Return" => %{
                       "items" => [
                         %{
                           "expression" => DecypherFragments.variable_ast("n"),
                           "alias" => %{"name" => 1}
                         }
                       ]
                     }
                   }
                 )
               )
    end

    test "halts on the first malformed RETURN item after a valid one" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [],
                   body: %{
                     "Return" => %{
                       "items" => [DecypherFragments.return_variable_item("n"), %{"alias" => nil}]
                     }
                   }
                 )
               )

      assert message =~ "RETURN item"
    end

    test "rejects an update-only query's missing RETURN gracefully" do
      assert {:ok, %Plan{steps: [], columns: []}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(clauses: [], body: "None")
               )
    end
  end
end
