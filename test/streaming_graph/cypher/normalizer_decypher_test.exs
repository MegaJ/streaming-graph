defmodule StreamingGraph.Cypher.Normalizer.DecypherTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parser.DecypherPort
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement

  @tier0_standing_query """
  MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
        (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
  WHERE write_event.type = "WRITE" AND read_event.type = "READ"
    AND delete_event.type = "DELETE" AND send_event.type = "SEND"
  RETURN DISTINCT id(file) AS fileId
  """

  test "lowers the tier-0 standing query AST directly into StandingQuery" do
    assert {:ok, parsed} = DecypherPort.parse(@tier0_standing_query)
    assert {:ok, sq} = Decypher.normalize_standing_query(parsed, name: "exfiltration")

    assert sq.root_subpattern_id == "file"
    assert sq.result_name == "fileId"

    assert %ChildSubpatternRequirement{
             direction: :incoming,
             edge_type: "EVENT",
             child_subpattern_id: "write_event"
           } in sq.subpatterns["file"].child_requirements
  end

  test "returns unsupported error for non-standing-query shape" do
    assert {:ok, parsed} = DecypherPort.parse("MATCH (n) SET n:Person RETURN n")
    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed)
  end

  test "rejects missing return alias" do
    query = """
    MATCH (n)
    WHERE n.type = 'X'
    RETURN DISTINCT id(n)
    """

    assert {:ok, parsed} = DecypherPort.parse(query)

    assert {:error, %Error{kind: :unsupported, message: "RETURN item must have alias"}} =
             Decypher.normalize_standing_query(parsed)
  end

  @tag skip: "https://github.com/MegaJ/streaming-graph/issues/78"
  test "supports node label predicates in tier-0 standing query shape" do
    query = """
    MATCH (n:Person)
    WHERE n.type = 'X'
    RETURN DISTINCT id(n) AS id
    """

    assert {:ok, parsed} = DecypherPort.parse(query)
    assert {:ok, sq} = Decypher.normalize_standing_query(parsed)

    assert {:property_equals, "type", "X"} in sq.subpatterns["n"].local_predicates
    # TODO(#78): also assert label predicate once labels are represented.
  end

  @tag skip: "https://github.com/MegaJ/streaming-graph/issues/78"
  test "supports inline node property predicates in tier-0 standing query shape" do
    query = """
    MATCH (n {type: 'X'})
    RETURN DISTINCT id(n) AS id
    """

    assert {:ok, parsed} = DecypherPort.parse(query)
    assert {:ok, sq} = Decypher.normalize_standing_query(parsed)

    assert {:property_equals, "type", "X"} in sq.subpatterns["n"].local_predicates
  end

  @tag skip: "https://github.com/MegaJ/streaming-graph/issues/78"
  test "rejects variable-length relationship ranges as unsupported" do
    query = """
    MATCH (n)-[:EVENT*1..2]->(m)
    WHERE n.type = 'X'
    RETURN DISTINCT id(n) AS id
    """

    assert {:ok, parsed} = DecypherPort.parse(query)

    assert {:error, %Error{kind: :unsupported}} =
             Decypher.normalize_standing_query(parsed)
  end
end
