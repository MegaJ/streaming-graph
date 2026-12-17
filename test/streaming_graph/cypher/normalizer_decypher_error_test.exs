defmodule StreamingGraph.Cypher.Normalizer.DecypherErrorTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parsed

  defp parsed(ast), do: %Parsed{text: "q", ast: ast, parser: Fake}

  test "rejects non-single-part query" do
    ast = %{"statements" => []}
    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed(ast))
  end

  test "rejects missing WHERE" do
    ast = %{
      "statements" => [
        %{
          "body" => %{
            "SingleQuery" => %{
              "kind" => %{
                "SinglePart" => %{
                  "clauses" => [%{"Reading" => %{"Match" => %{"pattern" => %{"parts" => []}}}}],
                  "body" => %{"Return" => %{"distinct" => true, "items" => []}}
                }
              }
            }
          }
        }
      ]
    }

    assert {:error, %Error{kind: :unsupported, message: "missing where_clause in decypher AST"}} =
             Decypher.normalize_standing_query(parsed(ast))
  end

  test "rejects unsupported return shape" do
    assert {:ok, parsed} = StreamingGraph.Cypher.Parser.DecypherPort.parse("MATCH (n) RETURN n")
    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed)
  end
end
