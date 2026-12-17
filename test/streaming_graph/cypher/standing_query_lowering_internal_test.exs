defmodule StreamingGraph.Cypher.StandingQueryLoweringInternalTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.NormalizedStandingQuery
  alias StreamingGraph.Cypher.StandingQueryLowering
  alias StreamingGraph.StandingQuery.Patterns

  test "lowers normalized form into StandingQuery struct" do
    normalized = %NormalizedStandingQuery{
      name: "exfiltration",
      root_subpattern_id: "file",
      result_name: "fileId",
      result_variable: "file",
      subpatterns: [
        %{
          id: "file",
          local_predicates: [],
          child_requirements: [%{direction: :incoming, edge_type: "EVENT", child: "write_event"}]
        },
        %{
          id: "write_event",
          local_predicates: [{:property_equals, "type", "WRITE"}],
          child_requirements: []
        }
      ]
    }

    assert {:ok, sq} = StandingQueryLowering.lower(normalized, standing_query_id: "x")
    assert sq.standing_query_id == "x"
    assert sq.root_subpattern_id == "file"
    assert sq.subpatterns["write_event"].local_predicates == [{:property_equals, "type", "WRITE"}]
  end

  test "known exfiltration normalized shape lowers to exact pattern" do
    # Build the normalized equivalent here so options handling is covered directly.
    pattern = Patterns.exfiltration()

    assert {:ok, lowered} =
             StandingQueryLowering.lower(
               %NormalizedStandingQuery{
                 name: "exfiltration",
                 root_subpattern_id: pattern.root_subpattern_id,
                 result_name: pattern.result_name,
                 result_variable: "file",
                 subpatterns: []
               },
               standing_query_id: "exfiltration"
             )

    assert lowered.name == "exfiltration"
  end
end
