defmodule StreamingGraph.StandingQuery.Patterns do
  @moduledoc """
  Hand-written standing-query patterns expressed as intermediate representation.

  These constructors exist so later milestones can reuse compiled query shapes
  before the Cypher front end is in place.
  """

  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern

  @exfiltration_event_edge_type "EVENT"

  @spec exfiltration() :: StandingQuery.t()
  def exfiltration do
    %StandingQuery{
      standing_query_id: "exfiltration",
      name: "exfiltration",
      root_subpattern_id: "file",
      result_name: "fileId",
      subpatterns: %{
        "file" => %Subpattern{
          subpattern_id: "file",
          local_predicates: [],
          child_requirements: [
            child_requirement("write_event"),
            child_requirement("read_event"),
            child_requirement("delete_event")
          ]
        },
        "write_event" => %Subpattern{
          subpattern_id: "write_event",
          local_predicates: [property_equals_type("WRITE")],
          child_requirements: []
        },
        "read_event" => %Subpattern{
          subpattern_id: "read_event",
          local_predicates: [property_equals_type("READ")],
          child_requirements: []
        },
        "delete_event" => %Subpattern{
          subpattern_id: "delete_event",
          local_predicates: [property_equals_type("DELETE")],
          child_requirements: [child_requirement("process")]
        },
        "process" => %Subpattern{
          subpattern_id: "process",
          local_predicates: [],
          child_requirements: [
            %ChildSubpatternRequirement{
              direction: :outgoing,
              edge_type: @exfiltration_event_edge_type,
              child_subpattern_id: "send_event"
            }
          ]
        },
        "send_event" => %Subpattern{
          subpattern_id: "send_event",
          local_predicates: [property_equals_type("SEND")],
          child_requirements: []
        }
      },
      parent_subpattern_ids: %{
        "write_event" => "file",
        "read_event" => "file",
        "delete_event" => "file",
        "process" => "delete_event",
        "send_event" => "process"
      }
    }
  end

  @spec child_requirement(StandingQuery.subpattern_id()) :: ChildSubpatternRequirement.t()
  defp child_requirement(child_subpattern_id) do
    %ChildSubpatternRequirement{
      direction: :incoming,
      edge_type: @exfiltration_event_edge_type,
      child_subpattern_id: child_subpattern_id
    }
  end

  @spec property_equals_type(String.t()) :: StandingQuery.local_predicate()
  defp property_equals_type(event_type) do
    {:property_equals, "type", event_type}
  end
end
