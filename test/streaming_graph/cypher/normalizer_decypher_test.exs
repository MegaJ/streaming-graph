defmodule StreamingGraph.Cypher.Normalizer.DecypherTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parser.DecypherPort

  @tier0_standing_query """
  MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
        (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
  WHERE write_event.type = "WRITE" AND read_event.type = "READ"
    AND delete_event.type = "DELETE" AND send_event.type = "SEND"
  RETURN DISTINCT id(file) AS fileId
  """

  test "normalizes the tier-0 standing query AST into parser-agnostic form" do
    assert {:ok, parsed} = DecypherPort.parse(@tier0_standing_query)
    assert {:ok, normalized} = Decypher.normalize_standing_query(parsed, name: "exfiltration")

    assert normalized.root_subpattern_id == "file"
    assert normalized.result_name == "fileId"
    assert normalized.result_variable == "file"

    assert Enum.any?(normalized.subpatterns, fn subpattern ->
             subpattern.id == "file" and
               %{direction: :incoming, edge_type: "EVENT", child: "write_event"} in subpattern.child_requirements
           end)
  end

  test "returns unsupported error for non-standing-query shape" do
    assert {:ok, parsed} = DecypherPort.parse("MATCH (n) SET n:Person RETURN n")
    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed)
  end
end
