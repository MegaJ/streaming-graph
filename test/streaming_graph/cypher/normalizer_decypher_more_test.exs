defmodule StreamingGraph.Cypher.Normalizer.DecypherMoreTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parsed

  defp parsed(ast), do: %Parsed{text: "q", ast: ast, parser: Fake}

  test "rejects query without return body" do
    ast = %{
      "statements" => [
        %{
          "body" => %{
            "SingleQuery" => %{
              "kind" => %{
                "SinglePart" => %{
                  "clauses" => [
                    %{
                      "Reading" => %{
                        "Match" => %{
                          "pattern" => %{"parts" => []},
                          "where_clause" => %{"Literal" => %{"Boolean" => true}}
                        }
                      }
                    }
                  ],
                  "body" => %{}
                }
              }
            }
          }
        }
      ]
    }

    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed(ast))
  end
end
