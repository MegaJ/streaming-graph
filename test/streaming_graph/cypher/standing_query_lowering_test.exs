defmodule StreamingGraph.Cypher.StandingQueryLoweringTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher
  alias StreamingGraph.StandingQuery.Patterns

  @tier0_standing_query """
  MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
        (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
  WHERE write_event.type = "WRITE" AND read_event.type = "READ"
    AND delete_event.type = "DELETE" AND send_event.type = "SEND"
  RETURN DISTINCT id(file) AS fileId
  """

  test "tier-0 standing query string parses, validates, and lowers to exfiltration pattern" do
    assert {:ok, standing_query} =
             Cypher.parse_and_lower_standing_query(@tier0_standing_query,
               name: "exfiltration",
               standing_query_id: "exfiltration"
             )

    assert standing_query == Patterns.exfiltration()
  end
end
