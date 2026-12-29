defmodule StreamingGraph.StandingQuery.EvaluatorTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeState
  alias StreamingGraph.NodeSubpattern
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Evaluator
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Subpattern
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.SubpatternState

  describe "evaluate_subpattern/3 local predicates" do
    test "supports property_equals, null checks, regex, and labels" do
      node_id = NodeId.from_values(["eval-local"])

      standing_query =
        single_node_query("local-check", [
          {:property_equals, "type", "SEND"},
          {:property_is_null, "deleted_at"},
          {:property_is_not_null, "object"},
          {:property_matches_regex, "object", ~r/^\/tmp\/.+\.txt$/},
          {:has_label, "EndpointEvent"}
        ])

      matching_node = %NodeState{
        node_id: node_id,
        properties: %{"type" => "SEND", "object" => "/tmp/secret.txt"},
        labels: MapSet.new(["EndpointEvent"]),
        standing_query_states: %{
          %SubpatternReference{standing_query_id: "local-check", subpattern_id: "root"} =>
            %SubpatternState{
              subscribers: %{:standing_query_manager => nil}
            }
        }
      }

      {updated_node, messages} =
        Evaluator.evaluate_subpattern(matching_node, standing_query, "root")

      assert messages == [
               {:standing_query_manager, {:standing_query_matched, "local-check", node_id}}
             ]

      assert updated_node.standing_query_states[
               %SubpatternReference{standing_query_id: "local-check", subpattern_id: "root"}
             ].last_answers_sent == %{
               :standing_query_manager => true
             }
    end

    test "fails when any local predicate does not hold" do
      node_id = NodeId.from_values(["eval-local-fail"])
      regex = ~r/^\/tmp\/.+\.txt$/

      standing_query =
        single_node_query("local-fail", [
          {:property_equals, "type", "SEND"},
          {:property_is_null, "deleted_at"},
          {:property_is_not_null, "object"},
          {:property_matches_regex, "object", regex},
          {:has_label, "EndpointEvent"}
        ])

      base_node = %NodeState{
        node_id: node_id,
        properties: %{"type" => "SEND", "object" => "/tmp/secret.txt"},
        labels: MapSet.new(["EndpointEvent"]),
        standing_query_states: %{
          %SubpatternReference{standing_query_id: "local-fail", subpattern_id: "root"} =>
            %SubpatternState{
              subscribers: %{:standing_query_manager => nil}
            }
        }
      }

      non_matching_variants = [
        put_in(base_node.properties["type"], "READ"),
        %{base_node | properties: Map.delete(base_node.properties, "type")},
        put_in(base_node.properties["deleted_at"], 123),
        %{base_node | properties: Map.delete(base_node.properties, "object")},
        put_in(base_node.properties["object"], "/var/log/syslog"),
        put_in(base_node.properties["object"], 42),
        %{base_node | labels: MapSet.new()}
      ]

      Enum.each(non_matching_variants, fn variant_node ->
        {_updated, messages} = Evaluator.evaluate_subpattern(variant_node, standing_query, "root")
        assert messages == []
      end)
    end
  end

  describe "evaluate_subpattern/3 skipped work" do
    test "does not subscribe to candidate neighbors when local predicates fail" do
      delete_id = NodeId.from_values(["eval-skip-delete"])
      neighbor_id = NodeId.from_values(["eval-skip-neighbor"])

      node_state = %NodeState{
        node_id: delete_id,
        properties: %{"type" => "READ"},
        half_edges: MapSet.new([{:incoming, "EVENT", neighbor_id}])
      }

      {updated_node, messages} =
        Evaluator.evaluate_subpattern(node_state, Patterns.exfiltration(), "delete_event")

      assert messages == []

      assert updated_node.standing_query_states[
               %SubpatternReference{
                 standing_query_id: "exfiltration",
                 subpattern_id: "delete_event"
               }
             ].subscribed_to ==
               MapSet.new()
    end

    test "still retracts a previous answer when local predicates stop holding" do
      delete_id = NodeId.from_values(["eval-skip-retract"])
      parent_id = NodeId.from_values(["eval-skip-parent"])

      node_state = %NodeState{
        node_id: delete_id,
        properties: %{"type" => "READ"},
        standing_query_states: %{
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "delete_event"} =>
            %SubpatternState{
              subscribers: %{parent_id => nil},
              last_answers_sent: %{parent_id => true}
            }
        }
      }

      {updated_node, messages} =
        Evaluator.evaluate_subpattern(node_state, Patterns.exfiltration(), "delete_event")

      assert messages == [
               {parent_id,
                {:subpattern_answer_changed, "exfiltration", "delete_event", delete_id, false}}
             ]

      assert updated_node.standing_query_states[
               %SubpatternReference{
                 standing_query_id: "exfiltration",
                 subpattern_id: "delete_event"
               }
             ].last_answers_sent ==
               %{parent_id => false}
    end
  end

  describe "neighbor_ids/3" do
    test "returns the set of neighbors for one direction and edge type" do
      node_id = NodeId.from_values(["eval-neighbors"])
      first_id = NodeId.from_values(["eval-neighbor-first"])
      second_id = NodeId.from_values(["eval-neighbor-second"])

      node_state = %NodeState{
        node_id: node_id,
        half_edges:
          MapSet.new([
            {:incoming, "EVENT", first_id},
            {:incoming, "EVENT", second_id},
            {:incoming, "NEXT", first_id},
            {:outgoing, "EVENT", first_id}
          ])
      }

      assert Evaluator.neighbor_ids(node_state, :incoming, "EVENT") ==
               MapSet.new([first_id, second_id])

      assert Evaluator.neighbor_ids(node_state, :outgoing, "EVENT") == MapSet.new([first_id])
      assert Evaluator.neighbor_ids(node_state, :incoming, "MISSING") == MapSet.new()
    end
  end

  describe "evaluate_subpattern/3 child requirements and subscriptions" do
    test "subscribes to candidate neighbors with reciprocal half-edge and does not duplicate" do
      file_id = NodeId.from_values(["eval-file"])
      write_id = NodeId.from_values(["eval-write"])
      unrelated_out_id = NodeId.from_values(["eval-unrelated-out"])
      unrelated_type_id = NodeId.from_values(["eval-unrelated-type"])

      standing_query = Patterns.exfiltration()

      file_node = %NodeState{
        node_id: file_id,
        half_edges:
          MapSet.new([
            {:incoming, "EVENT", write_id},
            {:outgoing, "EVENT", unrelated_out_id},
            {:incoming, "NEXT", unrelated_type_id}
          ]),
        standing_query_states: %{
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "file"} =>
            %SubpatternState{
              subscribers: %{:standing_query_manager => nil}
            }
        }
      }

      {after_first, first_messages} =
        Evaluator.evaluate_subpattern(file_node, standing_query, "file")

      expected_reciprocal = {:outgoing, "EVENT", file_id}

      assert MapSet.new(first_messages) ==
               MapSet.new([
                 {write_id,
                  {:subscribe_to_subpattern, "exfiltration", "write_event", file_id,
                   expected_reciprocal}},
                 {write_id,
                  {:subscribe_to_subpattern, "exfiltration", "read_event", file_id,
                   expected_reciprocal}},
                 {write_id,
                  {:subscribe_to_subpattern, "exfiltration", "delete_event", file_id,
                   expected_reciprocal}}
               ])

      subpattern_state =
        after_first.standing_query_states[
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "file"}
        ]

      assert subpattern_state.subscribed_to ==
               MapSet.new([
                 %NodeSubpattern{subpattern_id: "write_event", node_id: write_id},
                 %NodeSubpattern{subpattern_id: "read_event", node_id: write_id},
                 %NodeSubpattern{subpattern_id: "delete_event", node_id: write_id}
               ])

      # Re-evaluating without new neighbors emits no duplicate subscriptions.
      {_after_second, second_messages} =
        Evaluator.evaluate_subpattern(after_first, standing_query, "file")

      assert second_messages == []
    end

    test "subscribes using incoming reciprocal half-edge for outgoing child requirements" do
      process_id = NodeId.from_values(["eval-process"])
      send_id = NodeId.from_values(["eval-send"])
      standing_query = Patterns.exfiltration()

      process_node = %NodeState{
        node_id: process_id,
        half_edges: MapSet.new([{:outgoing, "EVENT", send_id}])
      }

      {_updated, messages} =
        Evaluator.evaluate_subpattern(process_node, standing_query, "process")

      assert messages == [
               {send_id,
                {:subscribe_to_subpattern, "exfiltration", "send_event", process_id,
                 {:incoming, "EVENT", process_id}}}
             ]
    end

    test "matches only when every child requirement has a candidate neighbor answering true" do
      file_id = NodeId.from_values(["eval-file-children"])
      write_id = NodeId.from_values(["eval-w"])
      read_id = NodeId.from_values(["eval-r"])
      delete_id = NodeId.from_values(["eval-d"])
      standing_query = Patterns.exfiltration()

      subpattern_state = %SubpatternState{
        subscribers: %{:standing_query_manager => nil},
        subscribed_to:
          MapSet.new(
            for child_subpattern_id <- ["write_event", "read_event", "delete_event"],
                neighbor_id <- [write_id, read_id, delete_id] do
              %NodeSubpattern{node_id: neighbor_id, subpattern_id: child_subpattern_id}
            end
          ),
        neighbors_by_answer: %{
          "write_event" => %{
            true => MapSet.new([write_id]),
            false => MapSet.new([read_id, delete_id])
          },
          "read_event" => %{
            true => MapSet.new([read_id]),
            false => MapSet.new([write_id, delete_id])
          },
          "delete_event" => %{
            true => MapSet.new(),
            false => MapSet.new([write_id, read_id, delete_id])
          }
        }
      }

      file_node = %NodeState{
        node_id: file_id,
        half_edges:
          MapSet.new([
            {:incoming, "EVENT", write_id},
            {:incoming, "EVENT", read_id},
            {:incoming, "EVENT", delete_id}
          ]),
        standing_query_states: %{
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "file"} =>
            subpattern_state
        }
      }

      {not_yet_node, not_yet_messages} =
        Evaluator.evaluate_subpattern(file_node, standing_query, "file")

      assert not_yet_messages == []

      file_state =
        SubpatternState.put_neighbor_answer(
          not_yet_node.standing_query_states[
            %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "file"}
          ],
          "delete_event",
          {delete_id, true}
        )

      ready_node =
        put_in(
          not_yet_node.standing_query_states[
            %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "file"}
          ],
          file_state
        )

      {_matched_node, matched_messages} =
        Evaluator.evaluate_subpattern(ready_node, standing_query, "file")

      assert matched_messages == [
               {:standing_query_manager, {:standing_query_matched, "exfiltration", file_id}}
             ]
    end
  end

  describe "build_notification_messages/3 half-edge gating and change-only delivery" do
    test "gates node subscriber notification on reciprocal half-edge and emits only on change" do
      child_id = NodeId.from_values(["eval-child"])
      parent_id = NodeId.from_values(["eval-parent"])
      required_half_edge = {:outgoing, "EVENT", parent_id}

      node_without_half_edge = %NodeState{
        node_id: child_id,
        standing_query_states: %{
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "write_event"} =>
            %SubpatternState{
              subscribers: %{parent_id => required_half_edge}
            }
        }
      }

      # Matches locally, but missing reciprocal half-edge -> answer stays false (nothing sent).
      {after_missing, messages_missing} =
        Evaluator.build_notification_messages(
          node_without_half_edge,
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "write_event"},
          true
        )

      assert messages_missing == []

      # Now reciprocal half-edge arrives -> false -> true transition sends notification.
      node_with_half_edge = %{after_missing | half_edges: MapSet.new([required_half_edge])}

      {after_held, messages_held} =
        Evaluator.build_notification_messages(
          node_with_half_edge,
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "write_event"},
          true
        )

      assert messages_held == [
               {parent_id,
                {:subpattern_answer_changed, "exfiltration", "write_event", child_id, true}}
             ]

      # Re-notifying with true emits nothing.
      {after_repeat, messages_repeat} =
        Evaluator.build_notification_messages(
          after_held,
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "write_event"},
          true
        )

      assert messages_repeat == []

      # Transition true -> false notifies subscriber, then false -> true notifies again.
      {after_retract, messages_retract} =
        Evaluator.build_notification_messages(
          after_repeat,
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "write_event"},
          false
        )

      assert messages_retract == [
               {parent_id,
                {:subpattern_answer_changed, "exfiltration", "write_event", child_id, false}}
             ]

      {_after_re_match, messages_re_match} =
        Evaluator.build_notification_messages(
          after_retract,
          %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "write_event"},
          true
        )

      assert messages_re_match == [
               {parent_id,
                {:subpattern_answer_changed, "exfiltration", "write_event", child_id, true}}
             ]
    end

    test "emits standing_query_matched on each manager false -> true transition only" do
      root_id = NodeId.from_values(["eval-root-toggle"])

      node_state = %NodeState{
        node_id: root_id,
        standing_query_states: %{
          %SubpatternReference{standing_query_id: "q1", subpattern_id: "root"} =>
            %SubpatternState{
              subscribers: %{:standing_query_manager => nil}
            }
        }
      }

      {after_first_true, first_messages} =
        Evaluator.build_notification_messages(
          node_state,
          %SubpatternReference{standing_query_id: "q1", subpattern_id: "root"},
          true
        )

      assert first_messages == [
               {:standing_query_manager, {:standing_query_matched, "q1", root_id}}
             ]

      {after_second_true, second_messages} =
        Evaluator.build_notification_messages(
          after_first_true,
          %SubpatternReference{standing_query_id: "q1", subpattern_id: "root"},
          true
        )

      assert second_messages == []

      {after_false, false_messages} =
        Evaluator.build_notification_messages(
          after_second_true,
          %SubpatternReference{standing_query_id: "q1", subpattern_id: "root"},
          false
        )

      assert false_messages == []

      {_after_re_true, re_true_messages} =
        Evaluator.build_notification_messages(
          after_false,
          %SubpatternReference{standing_query_id: "q1", subpattern_id: "root"},
          true
        )

      assert re_true_messages == [
               {:standing_query_manager, {:standing_query_matched, "q1", root_id}}
             ]
    end
  end

  describe "neighbor answer buckets" do
    property "true and false buckets stay disjoint and cover every answered neighbor" do
      check all(
              answers <-
                list_of({member_of(["neighbor-a", "neighbor-b", "neighbor-c"]), boolean()},
                  max_length: 20
                )
            ) do
        subpattern_state =
          Enum.reduce(answers, %SubpatternState{}, fn {neighbor_id, satisfied?}, acc ->
            SubpatternState.put_neighbor_answer(acc, "write_event", {neighbor_id, satisfied?})
          end)

        %{true => satisfied_ids, false => unsatisfied_ids} =
          Map.get(subpattern_state.neighbors_by_answer, "write_event", %{
            true => MapSet.new(),
            false => MapSet.new()
          })

        assert MapSet.disjoint?(satisfied_ids, unsatisfied_ids)

        assert MapSet.union(satisfied_ids, unsatisfied_ids) ==
                 MapSet.new(Enum.map(answers, fn {neighbor_id, _satisfied?} -> neighbor_id end))

        for neighbor_id <- ["neighbor-a", "neighbor-b", "neighbor-c"] do
          latest_answer =
            answers
            |> Enum.filter(fn {id, _satisfied?} -> id == neighbor_id end)
            |> List.last()

          case latest_answer do
            nil ->
              refute MapSet.member?(satisfied_ids, neighbor_id)
              refute MapSet.member?(unsatisfied_ids, neighbor_id)

            {_id, true} ->
              assert MapSet.member?(satisfied_ids, neighbor_id)

            {_id, false} ->
              assert MapSet.member?(unsatisfied_ids, neighbor_id)
          end
        end
      end
    end

    property "evaluator result matches a brute-force scan of the buckets" do
      check all(left_satisfied? <- boolean(), right_satisfied? <- boolean()) do
        query_id = "bucket-property"
        root_id = NodeId.from_values(["eval-bucket-root"])
        left_id = NodeId.from_values(["eval-bucket-left"])
        right_id = NodeId.from_values(["eval-bucket-right"])

        subpattern_state = %SubpatternState{
          subscribers: %{:standing_query_manager => nil},
          subscribed_to:
            MapSet.new([
              %NodeSubpattern{node_id: left_id, subpattern_id: "left"},
              %NodeSubpattern{node_id: right_id, subpattern_id: "right"}
            ]),
          neighbors_by_answer: %{
            "left" => %{true => MapSet.new(), false => MapSet.new()},
            "right" => %{true => MapSet.new(), false => MapSet.new()}
          }
        }

        subpattern_state =
          subpattern_state
          |> SubpatternState.put_neighbor_answer("left", {left_id, left_satisfied?})
          |> SubpatternState.put_neighbor_answer("right", {right_id, right_satisfied?})

        node_state = %NodeState{
          node_id: root_id,
          half_edges:
            MapSet.new([
              {:incoming, "LEFT", left_id},
              {:incoming, "RIGHT", right_id}
            ]),
          standing_query_states: %{
            %SubpatternReference{standing_query_id: query_id, subpattern_id: "root"} =>
              subpattern_state
          }
        }

        expected_match? = left_satisfied? and right_satisfied?

        {_updated_node, messages} =
          Evaluator.evaluate_subpattern(node_state, two_child_query(query_id), "root")

        match_messages =
          Enum.filter(messages, fn
            {_dest, {:standing_query_matched, ^query_id, ^root_id}} -> true
            _ -> false
          end)

        assert match_messages != [] == expected_match?
      end
    end
  end

  defp two_child_query(standing_query_id) do
    %StandingQuery{
      standing_query_id: standing_query_id,
      name: standing_query_id,
      root_subpattern_id: "root",
      result_name: "nodeId",
      subpatterns: %{
        "root" => %Subpattern{
          subpattern_id: "root",
          local_predicates: [],
          child_requirements: [
            %ChildSubpatternRequirement{
              direction: :incoming,
              edge_type: "LEFT",
              child_subpattern_id: "left"
            },
            %ChildSubpatternRequirement{
              direction: :incoming,
              edge_type: "RIGHT",
              child_subpattern_id: "right"
            }
          ]
        },
        "left" => %Subpattern{subpattern_id: "left"},
        "right" => %Subpattern{subpattern_id: "right"}
      },
      parent_subpattern_ids: %{"left" => "root", "right" => "root"}
    }
  end

  defp single_node_query(standing_query_id, local_predicates) do
    %StandingQuery{
      standing_query_id: standing_query_id,
      name: standing_query_id,
      root_subpattern_id: "root",
      result_name: "nodeId",
      subpatterns: %{
        "root" => %Subpattern{
          subpattern_id: "root",
          local_predicates: local_predicates,
          child_requirements: []
        }
      },
      parent_subpattern_ids: %{}
    }
  end
end
