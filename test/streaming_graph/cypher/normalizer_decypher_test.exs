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

  describe "tier-0 standing query lowering" do
    test "lowers the tier-0 standing query AST directly into StandingQuery" do
      assert {:ok, parsed} = DecypherPort.parse(@tier0_standing_query)

      assert {:ok, standing_query} =
               Decypher.normalize_standing_query(parsed, name: "exfiltration")

      assert standing_query.root_subpattern_id == "file"
      assert standing_query.result_name == "fileId"

      assert %ChildSubpatternRequirement{
               direction: :incoming,
               edge_type: "EVENT",
               child_subpattern_id: "write_event"
             } in standing_query.subpatterns["file"].child_requirements
    end

    test "normalizes left-direction relationship and preserves multiple predicates" do
      query = """
      MATCH (a)<-[:R]-(b)
      WHERE a.type = 'A' AND b.kind = 'B' AND a.name = 'x'
      RETURN DISTINCT id(a) AS aId
      """

      assert {:ok, parsed} = DecypherPort.parse(query)
      assert {:ok, standing_query} = Decypher.normalize_standing_query(parsed)

      a = standing_query.subpatterns["a"]

      assert Enum.any?(
               a.child_requirements,
               &(&1.direction == :incoming and &1.child_subpattern_id == "b")
             )

      assert {:property_equals, "type", "A"} in a.local_predicates
      assert {:property_equals, "name", "x"} in a.local_predicates
    end

    test "normalizes left-direction relationship from right endpoint" do
      query = """
      MATCH (a)<-[:R]-(b)
      WHERE a.type = 'A' AND b.type = 'B'
      RETURN DISTINCT id(b) AS bId
      """

      assert {:ok, parsed} = DecypherPort.parse(query)
      assert {:ok, standing_query} = Decypher.normalize_standing_query(parsed)

      b = standing_query.subpatterns["b"]

      assert Enum.any?(
               b.child_requirements,
               &(&1.direction == :outgoing and &1.child_subpattern_id == "a")
             )
    end

    test "normalizes right-direction relationship" do
      query = """
      MATCH (a)-[:R]->(b)
      WHERE a.type = 'A' AND b.type = 'B'
      RETURN DISTINCT id(a) AS aId
      """

      assert {:ok, parsed} = DecypherPort.parse(query)
      assert {:ok, standing_query} = Decypher.normalize_standing_query(parsed)

      a = standing_query.subpatterns["a"]

      assert Enum.any?(
               a.child_requirements,
               &(&1.direction == :outgoing and &1.child_subpattern_id == "b")
             )
    end

    test "normalizes disconnected match components using return variable as root" do
      query = """
      MATCH (n), (m)
      WHERE n.type = 'X' AND m.type = 'Y'
      RETURN DISTINCT id(m) AS id
      """

      assert {:ok, parsed} = DecypherPort.parse(query)
      assert {:ok, standing_query} = Decypher.normalize_standing_query(parsed)
      assert standing_query.root_subpattern_id == "m"
    end

    test "handles multiple predicates on same variable" do
      query = """
      MATCH (n)
      WHERE n.a = 'x' AND n.b = 'y'
      RETURN DISTINCT id(n) AS id
      """

      assert {:ok, parsed} = DecypherPort.parse(query)
      assert {:ok, standing_query} = Decypher.normalize_standing_query(parsed)

      assert [first_predicate, second_predicate] =
               standing_query.subpatterns["n"].local_predicates

      assert first_predicate == {:property_equals, "a", "x"}
      assert second_predicate == {:property_equals, "b", "y"}
    end
  end

  describe "unsupported shapes" do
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

    test "rejects query missing WHERE clause for tier-0 standing query" do
      query = "MATCH (n) RETURN DISTINCT id(n) AS id"

      assert {:ok, parsed} = DecypherPort.parse(query)
      assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed)
    end

    test "rejects bad match clause shape (no MATCH)" do
      query = "RETURN 1 AS x"

      assert {:ok, parsed} = DecypherPort.parse(query)

      assert {:error, %Error{kind: :unsupported}} =
               Decypher.normalize_standing_query(parsed)
    end

    test "rejects query without RETURN clause" do
      query = "MATCH (n) WHERE n.type = 'X' CREATE (m)"

      assert {:ok, parsed} = DecypherPort.parse(query)

      assert {:error, %Error{kind: :unsupported, message: "expected RETURN clause"}} =
               Decypher.normalize_standing_query(parsed)
    end

    test "rejects unnamed start or target node" do
      assert {:ok, first_parsed} =
               DecypherPort.parse(
                 "MATCH ()-[:R]->(m) WHERE m.type = 'X' RETURN DISTINCT id(m) AS id"
               )

      assert {:error, %Error{kind: :unsupported, message: "expected named node variable"}} =
               Decypher.normalize_standing_query(first_parsed)

      assert {:ok, second_parsed} =
               DecypherPort.parse(
                 "MATCH (n)-[:R]->() WHERE n.type = 'X' RETURN DISTINCT id(n) AS id"
               )

      assert {:error, %Error{kind: :unsupported, message: "expected named node variable"}} =
               Decypher.normalize_standing_query(second_parsed)
    end

    test "rejects undirected and untyped relationships" do
      assert {:ok, first_parsed} =
               DecypherPort.parse(
                 "MATCH (n)-[:R]-(m) WHERE n.type = 'X' RETURN DISTINCT id(n) AS id"
               )

      assert {:error, %Error{kind: :unsupported, message: "unsupported relationship direction"}} =
               Decypher.normalize_standing_query(first_parsed)

      assert {:ok, second_parsed} =
               DecypherPort.parse(
                 "MATCH (n)-->(m) WHERE n.type = 'X' RETURN DISTINCT id(n) AS id"
               )

      assert {:error, %Error{kind: :unsupported, message: "expected typed relationship"}} =
               Decypher.normalize_standing_query(second_parsed)
    end

    test "rejects non-DISTINCT RETURN and non-id RETURN expression" do
      assert {:ok, first_parsed} =
               DecypherPort.parse("MATCH (n) WHERE n.type = 'X' RETURN id(n) AS id")

      assert {:error,
              %Error{
                kind: :unsupported,
                message: "expected RETURN DISTINCT id(variable) AS alias"
              }} =
               Decypher.normalize_standing_query(first_parsed)

      assert {:ok, second_parsed} =
               DecypherPort.parse("MATCH (n) WHERE n.type = 'X' RETURN DISTINCT n AS id")

      assert {:error,
              %Error{kind: :unsupported, message: "RETURN expression must be id(variable)"}} =
               Decypher.normalize_standing_query(second_parsed)
    end
  end

  describe "future tier-0 extensions (#78)" do
    @tag skip: "https://github.com/MegaJ/streaming-graph/issues/78"
    test "supports node label predicates in tier-0 standing query shape" do
      query = """
      MATCH (n:Person)
      WHERE n.type = 'X'
      RETURN DISTINCT id(n) AS id
      """

      assert {:ok, parsed} = DecypherPort.parse(query)
      assert {:ok, standing_query} = Decypher.normalize_standing_query(parsed)

      assert {:property_equals, "type", "X"} in standing_query.subpatterns["n"].local_predicates
      # TODO(#78): also assert label predicate once labels are represented.
    end

    @tag skip: "https://github.com/MegaJ/streaming-graph/issues/78"
    test "supports inline node property predicates in tier-0 standing query shape" do
      query = """
      MATCH (n {type: 'X'})
      RETURN DISTINCT id(n) AS id
      """

      assert {:ok, parsed} = DecypherPort.parse(query)
      assert {:ok, standing_query} = Decypher.normalize_standing_query(parsed)

      assert [%{id: "n", local_predicates: predicates}] = standing_query.subpatterns
      assert {:property_equals, "type", "X"} in predicates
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
end
