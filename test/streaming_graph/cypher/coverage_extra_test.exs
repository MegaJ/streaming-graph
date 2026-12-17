defmodule StreamingGraph.Cypher.CoverageExtraTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parser.DecypherPort

  test "parse_and_lower_standing_query propagates parse errors" do
    assert {:error, %Error{kind: :syntax}} = Cypher.parse_and_lower_standing_query("RETURN;")
  end

  test "normalizer handles multiple predicates on same variable" do
    query = """
    MATCH (n)
    WHERE n.a = 'x' AND n.b = 'y'
    RETURN DISTINCT id(n) AS id
    """

    assert {:ok, parsed} = DecypherPort.parse(query)
    assert {:ok, normalized} = Decypher.normalize_standing_query(parsed)

    assert [%{id: "n", local_predicates: [p1, p2]}] = normalized.subpatterns
    assert p1 == {:property_equals, "a", "x"}
    assert p2 == {:property_equals, "b", "y"}
  end

  test "normalizer rejects bad match clause shape (no MATCH)" do
    query = "RETURN 1 AS x"

    assert {:ok, parsed} = DecypherPort.parse(query)

    assert {:error, %Error{kind: :unsupported}} =
             Decypher.normalize_standing_query(parsed)
  end
end
