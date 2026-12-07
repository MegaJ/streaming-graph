defmodule StreamingGraph.StandingQuery.PatternsTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Subpattern

  test "builds the exfiltration standing query pattern as hand-written intermediate representation" do
    standing_query = Patterns.exfiltration()

    assert %StandingQuery{} = standing_query
    assert standing_query.standing_query_id == "exfiltration"
    assert standing_query.name == "exfiltration"
    assert standing_query.root_subpattern_id == "file"
    assert standing_query.result_name == "fileId"

    assert %Subpattern{
             subpattern_id: "file",
             local_predicates: [],
             child_requirements: file_child_requirements
           } = StandingQuery.root_subpattern(standing_query)

    assert file_child_requirements == [
             %ChildSubpatternRequirement{
               direction: :incoming,
               edge_type: "EVENT",
               child_subpattern_id: "write_event"
             },
             %ChildSubpatternRequirement{
               direction: :incoming,
               edge_type: "EVENT",
               child_subpattern_id: "read_event"
             },
             %ChildSubpatternRequirement{
               direction: :incoming,
               edge_type: "EVENT",
               child_subpattern_id: "delete_event"
             }
           ]

    assert %Subpattern{
             subpattern_id: "write_event",
             local_predicates: [{:property_equals, "type", "WRITE"}],
             child_requirements: []
           } = Map.fetch!(standing_query.subpatterns, "write_event")

    assert %Subpattern{
             subpattern_id: "read_event",
             local_predicates: [{:property_equals, "type", "READ"}],
             child_requirements: []
           } = Map.fetch!(standing_query.subpatterns, "read_event")

    assert %Subpattern{
             subpattern_id: "delete_event",
             local_predicates: [{:property_equals, "type", "DELETE"}],
             child_requirements: [
               %ChildSubpatternRequirement{
                 direction: :incoming,
                 edge_type: "EVENT",
                 child_subpattern_id: "process"
               }
             ]
           } = Map.fetch!(standing_query.subpatterns, "delete_event")

    assert %Subpattern{
             subpattern_id: "process",
             local_predicates: [],
             child_requirements: [
               %ChildSubpatternRequirement{
                 direction: :outgoing,
                 edge_type: "EVENT",
                 child_subpattern_id: "send_event"
               }
             ]
           } = Map.fetch!(standing_query.subpatterns, "process")

    assert %Subpattern{
             subpattern_id: "send_event",
             local_predicates: [{:property_equals, "type", "SEND"}],
             child_requirements: []
           } = Map.fetch!(standing_query.subpatterns, "send_event")

    assert standing_query.parent_subpattern_ids == %{
             "write_event" => "file",
             "read_event" => "file",
             "delete_event" => "file",
             "process" => "delete_event",
             "send_event" => "process"
           }

    assert Map.keys(standing_query.subpatterns) |> Enum.sort() ==
             ["delete_event", "file", "process", "read_event", "send_event", "write_event"]
  end
end
