defmodule StreamingGraph.Cypher.Normalizer.OpenCypherTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalized.StandingQuery, as: NormalizedStandingQuery
  alias StreamingGraph.Cypher.Normalizer.OpenCypher

  @fixture "test/fixtures/cypher_ast_port_open_cypher/tier0_standing_query.json"

  test "normalizes tier-0 standing query fixture AST" do
    ast = @fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("ast")

    assert {:ok, %NormalizedStandingQuery{} = normalized} =
             OpenCypher.normalize_standing_query(ast)

    assert normalized.return == %{variable: "file", alias: "fileId"}

    assert [
             %{variable: "write_event", property: "type", value: "WRITE"},
             %{variable: "read_event", property: "type", value: "READ"},
             %{variable: "delete_event", property: "type", value: "DELETE"},
             %{variable: "send_event", property: "type", value: "SEND"}
           ] = normalized.where

    assert [
             [
               %{kind: :node, variable: "write_event"},
               %{kind: :relationship, direction: :right, edge_type: "EVENT"},
               %{kind: :node, variable: "file"},
               %{kind: :relationship, direction: :left, edge_type: "EVENT"},
               %{kind: :node, variable: "read_event"}
             ],
             [
               %{kind: :node, variable: "file"},
               %{kind: :relationship, direction: :left, edge_type: "EVENT"},
               %{kind: :node, variable: "delete_event"},
               %{kind: :relationship, direction: :left, edge_type: "EVENT"},
               %{kind: :node, variable: "process"},
               %{kind: :relationship, direction: :right, edge_type: "EVENT"},
               %{kind: :node, variable: "send_event"}
             ]
           ] = normalized.patterns
  end

  test "rejects query without return alias shape" do
    ast = @fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("ast")

    broken =
      put_in(
        ast,
        [
          "statements",
          Access.at(0),
          "kind",
          "Query",
          "query",
          "kind",
          "Regular",
          "head",
          "kind",
          "clauses",
          Access.at(1),
          "kind",
          "Return",
          "projection",
          "quantifier",
          "kind"
        ],
        "All"
      )

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             OpenCypher.normalize_standing_query(broken)
  end

  test "rejects unsupported where predicate" do
    ast = @fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("ast")

    broken =
      put_in(
        ast,
        [
          "statements",
          Access.at(0),
          "kind",
          "Query",
          "query",
          "kind",
          "Regular",
          "head",
          "kind",
          "clauses",
          Access.at(0),
          "kind",
          "Match",
          "where_clause",
          "kind"
        ],
        %{"Literal" => %{"kind" => %{"Boolean" => true}}}
      )

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             OpenCypher.normalize_standing_query(broken)
  end

  test "rejects relationship with unsupported direction" do
    ast = @fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("ast")

    broken =
      update_in(
        ast,
        [
          "statements",
          Access.at(0),
          "kind",
          "Query",
          "query",
          "kind",
          "Regular",
          "head",
          "kind",
          "clauses",
          Access.at(0),
          "kind",
          "Match",
          "pattern",
          "parts",
          Access.at(0),
          "kind",
          "path",
          "kind",
          "factors",
          Access.at(1),
          "kind",
          "Relationship",
          "direction",
          "kind"
        ],
        fn _ -> "Sideways" end
      )

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             OpenCypher.normalize_standing_query(broken)
  end

  test "rejects node with labels/properties" do
    ast = @fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("ast")

    broken =
      put_in(
        ast,
        [
          "statements",
          Access.at(0),
          "kind",
          "Query",
          "query",
          "kind",
          "Regular",
          "head",
          "kind",
          "clauses",
          Access.at(0),
          "kind",
          "Match",
          "pattern",
          "parts",
          Access.at(0),
          "kind",
          "path",
          "kind",
          "factors",
          Access.at(0),
          "kind",
          "Node",
          "labels"
        ],
        %{"bad" => true}
      )

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             OpenCypher.normalize_standing_query(broken)
  end
end
