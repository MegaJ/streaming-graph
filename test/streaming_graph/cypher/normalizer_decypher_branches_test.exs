defmodule StreamingGraph.Cypher.Normalizer.DecypherBranchesTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parser.DecypherPort

  test "normalizes left-direction relationship and preserves multiple predicates" do
    query = """
    MATCH (a)<-[:R]-(b)
    WHERE a.type = 'A' AND b.kind = 'B' AND a.name = 'x'
    RETURN DISTINCT id(a) AS aId
    """

    assert {:ok, parsed} = DecypherPort.parse(query)
    assert {:ok, sq} = Decypher.normalize_standing_query(parsed)

    a = sq.subpatterns["a"]

    assert Enum.any?(
             a.child_requirements,
             &(&1.direction == :incoming and &1.child_subpattern_id == "b")
           )

    assert {:property_equals, "type", "A"} in a.local_predicates
    assert {:property_equals, "name", "x"} in a.local_predicates
  end

  test "normalizes right-direction relationship" do
    query = """
    MATCH (a)-[:R]->(b)
    WHERE a.type = 'A' AND b.type = 'B'
    RETURN DISTINCT id(a) AS aId
    """

    assert {:ok, parsed} = DecypherPort.parse(query)
    assert {:ok, sq} = Decypher.normalize_standing_query(parsed)

    a = sq.subpatterns["a"]

    assert Enum.any?(
             a.child_requirements,
             &(&1.direction == :outgoing and &1.child_subpattern_id == "b")
           )
  end

  test "lowering propagates normalizer errors through API" do
    assert {:error, %StreamingGraph.Cypher.Error{kind: :unsupported}} =
             Cypher.parse_and_lower_standing_query("MATCH (n) SET n.x = 1 RETURN n")
  end
end
