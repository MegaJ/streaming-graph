defmodule StreamingGraph.Cypher.Normalizer.DecypherErrorTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parser.DecypherPort

  test "normalizes disconnected match components using return variable as root" do
    query = """
    MATCH (n), (m)
    WHERE n.type = 'X' AND m.type = 'Y'
    RETURN DISTINCT id(m) AS id
    """

    assert {:ok, parsed} = DecypherPort.parse(query)
    assert {:ok, normalized} = Decypher.normalize_standing_query(parsed)
    assert normalized.root_subpattern_id == "m"
    assert normalized.result_variable == "m"
  end
end
