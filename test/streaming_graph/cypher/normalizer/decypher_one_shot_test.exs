defmodule StreamingGraph.Cypher.Normalizer.Decypher.OneShotTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher.OneShot
  alias StreamingGraph.Cypher.Parser.DecypherPort
  alias StreamingGraph.OneShot.Plan

  describe "unsupported clause rejection" do
    test "rejects SET naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) SET n.x = 1 RETURN n")

      assert message =~ "SET"
    end

    test "rejects CREATE naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) CREATE (n)-[:R]->(m) RETURN n")

      assert message =~ "CREATE"
    end

    test "rejects a multi-part query naming WITH" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) WITH n AS m RETURN m")

      assert message =~ "WITH"
    end

    test "rejects DELETE naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) DELETE n")

      assert message =~ "DELETE"
    end

    test "rejects MERGE naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) MERGE (m) RETURN n")

      assert message =~ "MERGE"
    end

    test "rejects UNWIND naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("UNWIND [1, 2] AS x RETURN x")

      assert message =~ "UNWIND"
    end

    test "rejects CALL naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) CALL recentNodes(1) RETURN n")

      assert message =~ "CALL"
    end

    test "rejects OPTIONAL MATCH naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) OPTIONAL MATCH (m) RETURN n")

      assert message =~ "OPTIONAL MATCH"
    end

    test "rejects RETURN * naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) RETURN *")

      assert message =~ "RETURN *"
    end

    test "rejects ORDER BY, SKIP, and LIMIT naming the constructs" do
      for {query_text, construct} <- [
            {"MATCH (n) RETURN n ORDER BY n.x", "ORDER BY"},
            {"MATCH (n) RETURN n SKIP 1", "SKIP"},
            {"MATCH (n) RETURN n LIMIT 2", "LIMIT"}
          ] do
        assert {:error, %Error{kind: :unsupported, message: message}} = lower_one_shot(query_text)
        assert message =~ construct
      end
    end

    test "rejects a UNION naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) RETURN n UNION MATCH (m) RETURN m")

      assert message =~ "UNION"
    end
  end

  describe "supported query shape" do
    test "accepts a MATCH with WHERE and RETURN [DISTINCT] and yields a plan" do
      assert {:ok, %Plan{}} =
               lower_one_shot(~s|MATCH (n) WHERE n.x = "WRITE" RETURN DISTINCT n|)
    end
  end

  describe "pattern rejection" do
    test "rejects an anonymous node with the shared pattern error" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R]->() RETURN a")

      assert message =~ "named node variable"
    end

    test "rejects a property map in a pattern node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n {a: 1}) RETURN n")

      assert message =~ "property maps in MATCH patterns"
    end

    test "rejects inline WHERE in a pattern node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n WHERE n.x = 1) RETURN n")

      assert message =~ "inline WHERE in MATCH patterns"
    end

    test "rejects a relationship variable" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[r:R]->(b) RETURN a")

      assert message =~ "relationship variables"
    end

    test "rejects a variable-length relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R*1..2]->(b) RETURN a")

      assert message =~ "variable-length relationships"
    end

    test "rejects a relationship property map" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R {x: 1}]->(b) RETURN a")

      assert message =~ "relationship property maps"
    end

    test "rejects inline WHERE on a relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R WHERE a.x = 1]->(b) RETURN a")

      assert message =~ "inline WHERE on relationships"
    end

    test "rejects an untyped relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-->(b) RETURN a")

      assert message =~ "typed relationship"
    end

    test "rejects an undirected relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R]-(b) RETURN a")

      assert message =~ "relationship direction"
    end

    test "rejects a multi-type relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:A|B]->(b) RETURN a")

      assert message =~ "typed relationship"
    end
  end

  # Parses a query and lowers it through the one-shot normalizer.
  defp lower_one_shot(query_text) do
    with {:ok, parsed} <- DecypherPort.parse(query_text) do
      OneShot.normalize_one_shot_query(parsed)
    end
  end
end
