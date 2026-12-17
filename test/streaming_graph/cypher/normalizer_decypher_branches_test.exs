defmodule StreamingGraph.Cypher.Normalizer.DecypherBranchesTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parsed

  defp parsed(ast), do: %Parsed{text: "q", ast: ast, parser: Fake}

  test "rejects missing match clause" do
    ast = %{
      "statements" => [
        %{
          "body" => %{
            "SingleQuery" => %{
              "kind" => %{
                "SinglePart" => %{
                  "clauses" => [%{"Reading" => %{}}],
                  "body" => %{"Return" => %{}}
                }
              }
            }
          }
        }
      ]
    }

    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed(ast))
  end

  test "rejects return without alias" do
    query = "MATCH (n) RETURN DISTINCT id(n)"
    assert {:ok, parsed} = StreamingGraph.Cypher.Parser.DecypherPort.parse(query)
    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed)
  end

  test "rejects unsupported predicate" do
    query = """
    MATCH (a)-[:R]->(b)
    WHERE a.name STARTS WITH "x"
    RETURN DISTINCT id(a) AS aId
    """

    assert {:ok, parsed} = StreamingGraph.Cypher.Parser.DecypherPort.parse(query)
    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed)
  end

  test "rejects non-id return expression" do
    query = """
    MATCH (a)-[:R]->(b)
    WHERE a.type = "X"
    RETURN DISTINCT a AS aId
    """

    assert {:ok, parsed} = StreamingGraph.Cypher.Parser.DecypherPort.parse(query)
    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed)
  end
end
