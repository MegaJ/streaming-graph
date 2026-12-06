defmodule StreamingGraph.StandingQueryTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern

  test "represents the exfiltration standing query shape from the architecture" do
    standing_query = %StandingQuery{
      standing_query_id: "exfiltration",
      name: "exfiltration-watch",
      root_subpattern_id: "root_file",
      result_column_name: "fileId",
      subpatterns: %{
        "root_file" => %Subpattern{
          subpattern_id: "root_file",
          local_predicates: [],
          child_requirements: [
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
        },
        "write_event" => %Subpattern{
          subpattern_id: "write_event",
          local_predicates: [{:property_equals, "type", "WRITE"}]
        },
        "read_event" => %Subpattern{
          subpattern_id: "read_event",
          local_predicates: [{:property_equals, "type", "READ"}]
        },
        "delete_event" => %Subpattern{
          subpattern_id: "delete_event",
          local_predicates: [{:property_equals, "type", "DELETE"}],
          child_requirements: [
            %ChildSubpatternRequirement{
              direction: :incoming,
              edge_type: "EVENT",
              child_subpattern_id: "process"
            }
          ]
        },
        "process" => %Subpattern{
          subpattern_id: "process",
          child_requirements: [
            %ChildSubpatternRequirement{
              direction: :outgoing,
              edge_type: "EVENT",
              child_subpattern_id: "send_event"
            }
          ]
        },
        "send_event" => %Subpattern{
          subpattern_id: "send_event",
          local_predicates: [{:property_equals, "type", "SEND"}]
        }
      },
      parent_subpattern_ids: %{
        "write_event" => "root_file",
        "read_event" => "root_file",
        "delete_event" => "root_file",
        "process" => "delete_event",
        "send_event" => "process"
      }
    }

    assert standing_query.standing_query_id == "exfiltration"
    assert standing_query.root_subpattern_id == "root_file"
    assert standing_query.result_column_name == "fileId"

    root_subpattern = StandingQuery.root_subpattern(standing_query)
    assert root_subpattern.local_predicates == []

    assert [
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
           ] = root_subpattern.child_requirements

    assert standing_query.parent_subpattern_ids["send_event"] == "process"
  end
end
