defmodule StreamingGraph.Cypher.Normalizer.DecypherMoreTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parser.DecypherPort

  test "rejects query missing WHERE clause for tier-0 standing query" do
    query = "MATCH (n) RETURN DISTINCT id(n) AS id"

    assert {:ok, parsed} = DecypherPort.parse(query)
    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed)
  end
end
