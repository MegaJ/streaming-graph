defmodule StreamingGraph.Testing.BatchMatcherTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern
  alias StreamingGraph.Testing.BatchMatcher
  alias StreamingGraph.Testing.HalfEdge

  test "finds the file that satisfies the exfiltration tree" do
    graph = %{
      "file" =>
        node(%{}, [], [
          {:incoming, "EVENT", "write_event"},
          {:incoming, "EVENT", "read_event"},
          {:incoming, "EVENT", "delete_event"}
        ]),
      "benign_file" => node(%{}, [], [{:incoming, "EVENT", "benign_write_event"}]),
      "benign_write_event" =>
        node(%{"type" => "WRITE"}, [], [{:outgoing, "EVENT", "benign_file"}]),
      "write_event" => node(%{"type" => "WRITE"}, [], [{:outgoing, "EVENT", "file"}]),
      "read_event" => node(%{"type" => "READ"}, [], [{:outgoing, "EVENT", "file"}]),
      "delete_event" =>
        node(%{"type" => "DELETE"}, [], [
          {:outgoing, "EVENT", "file"},
          {:incoming, "EVENT", "process"}
        ]),
      "process" =>
        node(%{}, [], [{:outgoing, "EVENT", "delete_event"}, {:outgoing, "EVENT", "send_event"}]),
      "send_event" => node(%{"type" => "SEND"}, [], [{:incoming, "EVENT", "process"}])
    }

    assert MapSet.new(["file"]) == BatchMatcher.match(graph, exfiltration_standing_query())
  end

  test "accepts named half-edge structs as well as engine tuples" do
    graph = %{
      "root" =>
        node(%{}, [], [
          %HalfEdge{direction: :incoming, edge_type: "EVENT", neighbor_id: "write_event"}
        ]),
      "write_event" =>
        node(%{"type" => "WRITE"}, [], [
          %HalfEdge{direction: :outgoing, edge_type: "EVENT", neighbor_id: "root"}
        ])
    }

    assert MapSet.new(["root"]) == BatchMatcher.match(graph, one_event_standing_query())
  end

  test "backtracks over candidate neighbors and rejects candidates failing local predicates" do
    graph = %{
      "root" =>
        node(%{}, [], [
          {:incoming, "EVENT", "bad_candidate"},
          {:incoming, "EVENT", "wrong_type_candidate"},
          {:incoming, "EVENT", "good_candidate"}
        ]),
      "bad_candidate" => node(%{"type" => "WRITE"}, [], [{:outgoing, "EVENT", "root"}]),
      "wrong_type_candidate" =>
        node(%{"type" => "READ"}, [], [
          {:outgoing, "EVENT", "root"},
          {:outgoing, "NEXT", "marker"}
        ]),
      "good_candidate" =>
        node(%{"type" => "WRITE"}, [], [
          {:outgoing, "EVENT", "root"},
          {:outgoing, "NEXT", "marker"}
        ]),
      "marker" => node(%{}, ["Marker"], [{:incoming, "NEXT", "good_candidate"}])
    }

    assert MapSet.new(["root"]) == BatchMatcher.match(graph, nested_standing_query())
  end

  test "raises when a candidate neighbor is missing the reciprocal half-edge" do
    # This is a fully reified graph, not a live graph with a write still in
    # flight. A half-edge without its complement is therefore an invariant
    # violation, so the oracle must fail loudly instead of reporting no match.
    graph = %{
      "root" => node(%{}, [], [{:incoming, "EVENT", "write_event"}]),
      "write_event" => node(%{"type" => "WRITE"}, [], [])
    }

    assert_raise ArgumentError, ~r/missing reciprocal half-edge/, fn ->
      BatchMatcher.match(graph, one_event_standing_query())
    end
  end

  test "matches files named alpha with a .txt path that are not deleted and labeled File" do
    # The pattern describes a File node with name "alpha", a path ending in
    # ".txt", and a null deleted_at property. Cypher treats a missing property
    # as null, so a node without deleted_at also counts as "not deleted".
    matching_properties = %{
      "name" => "alpha",
      "deleted_at" => nil,
      "path" => "/tmp/file.txt"
    }

    graph = %{
      # Satisfies every predicate.
      "matching" => node(matching_properties, ["File"], []),
      # deleted_at is absent instead of explicitly nil; both mean null.
      "missing_null_property" =>
        node(%{"name" => "alpha", "path" => "/tmp/file.txt"}, ["File"], []),
      # Fails property_equals because the name is "beta".
      "wrong_name" => node(%{matching_properties | "name" => "beta"}, ["File"], []),
      # Fails property_is_null because deleted_at has a timestamp.
      "not_null" => node(%{matching_properties | "deleted_at" => "2026-12-06"}, ["File"], []),
      # Fails property_is_not_null because the path is absent.
      "missing_path" => node(%{"name" => "alpha", "deleted_at" => nil}, ["File"], []),
      # Fails the regex because the path does not end in ".txt".
      "not_txt" => node(%{matching_properties | "path" => "/tmp/file.log"}, ["File"], []),
      # Fails has_label because the node has no labels.
      "unlabeled" => node(matching_properties, [], [])
    }

    assert MapSet.new(["matching", "missing_null_property"]) ==
             BatchMatcher.match(graph, predicate_standing_query())
  end

  defp node(properties, labels, half_edges) do
    %{
      properties: properties,
      labels: MapSet.new(labels),
      half_edges: MapSet.new(half_edges)
    }
  end

  defp exfiltration_standing_query do
    %StandingQuery{
      standing_query_id: "exfiltration",
      root_subpattern_id: "root_file",
      result_name: "fileId",
      subpatterns: %{
        "root_file" => %Subpattern{
          subpattern_id: "root_file",
          child_requirements: [
            requirement(:incoming, "EVENT", "write_event"),
            requirement(:incoming, "EVENT", "read_event"),
            requirement(:incoming, "EVENT", "delete_event")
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
          child_requirements: [requirement(:incoming, "EVENT", "process")]
        },
        "process" => %Subpattern{
          subpattern_id: "process",
          child_requirements: [requirement(:outgoing, "EVENT", "send_event")]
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
  end

  defp nested_standing_query do
    %StandingQuery{
      standing_query_id: "nested",
      root_subpattern_id: "root",
      result_name: "rootId",
      subpatterns: %{
        "root" => %Subpattern{
          subpattern_id: "root",
          child_requirements: [requirement(:incoming, "EVENT", "write_event")]
        },
        "write_event" => %Subpattern{
          subpattern_id: "write_event",
          local_predicates: [{:property_equals, "type", "WRITE"}],
          child_requirements: [requirement(:outgoing, "NEXT", "marker")]
        },
        "marker" => %Subpattern{
          subpattern_id: "marker",
          local_predicates: [{:has_label, "Marker"}]
        }
      },
      parent_subpattern_ids: %{"write_event" => "root", "marker" => "write_event"}
    }
  end

  defp one_event_standing_query do
    %StandingQuery{
      standing_query_id: "one-event",
      root_subpattern_id: "root",
      result_name: "rootId",
      subpatterns: %{
        "root" => %Subpattern{
          subpattern_id: "root",
          child_requirements: [requirement(:incoming, "EVENT", "write_event")]
        },
        "write_event" => %Subpattern{
          subpattern_id: "write_event",
          local_predicates: [{:property_equals, "type", "WRITE"}]
        }
      },
      parent_subpattern_ids: %{"write_event" => "root"}
    }
  end

  defp predicate_standing_query do
    %StandingQuery{
      standing_query_id: "predicates",
      root_subpattern_id: "root",
      result_name: "nodeId",
      subpatterns: %{
        "root" => %Subpattern{
          subpattern_id: "root",
          local_predicates: [
            {:property_equals, "name", "alpha"},
            {:property_is_null, "deleted_at"},
            {:property_is_not_null, "path"},
            {:property_matches_regex, "path", ~r/\.txt$/},
            {:has_label, "File"}
          ]
        }
      }
    }
  end

  defp requirement(direction, edge_type, child_subpattern_id) do
    %ChildSubpatternRequirement{
      direction: direction,
      edge_type: edge_type,
      child_subpattern_id: child_subpattern_id
    }
  end
end
