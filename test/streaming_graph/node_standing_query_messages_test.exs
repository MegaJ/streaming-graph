defmodule StreamingGraph.NodeStandingQueryMessagesTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry, as: StandingQueryRegistry
  alias StreamingGraph.SubpatternState
  alias StreamingGraph.Testing

  setup do
    StandingQueryRegistry.clear()
    :ok
  end

  test "node init records root participation for registered standing queries" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(standing_query)

    node_id = NodeId.from_values(["m4b-node-init", System.unique_integer([:positive])])

    snapshot = NodeRouter.get_node_snapshot(node_id)

    assert %SubpatternState{} =
             Map.fetch!(snapshot.standing_query_states, {"exfiltration", "file"})
  end

  test "node with no registered standing queries has no standing-query state" do
    node_id = NodeId.from_values(["m4b-node-no-sq", System.unique_integer([:positive])])

    snapshot = NodeRouter.get_node_snapshot(node_id)

    assert snapshot.standing_query_states == %{}
    refute Map.has_key?(snapshot.standing_query_states, {"exfiltration", "file"})
  end

  test "node handles standing-query subscription and answer messages" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(standing_query)

    node_id = NodeId.from_values(["m4b-node-messages", System.unique_integer([:positive])])
    subscriber_id = NodeId.from_values(["m4b-subscriber", System.unique_integer([:positive])])
    answering_node_id = NodeId.from_values(["m4b-answering", System.unique_integer([:positive])])

    required_half_edge = {:outgoing, "EVENT", node_id}
    answer_satisfied? = true

    # The node started after this query was put into the registry, so init already
    # recorded root participation for it.
    :ok =
      NodeRouter.send_to_node(
        node_id,
        {:subscribe_to_subpattern, "exfiltration", "file", subscriber_id, required_half_edge}
      )

    :ok =
      NodeRouter.send_to_node(
        node_id,
        {:subpattern_answer_changed, "exfiltration", "write_event", answering_node_id,
         answer_satisfied?}
      )

    Testing.wait_for_quiescence()

    snapshot = NodeRouter.get_node_snapshot(node_id)
    subpattern_state = Map.fetch!(snapshot.standing_query_states, {"exfiltration", "file"})

    assert subpattern_state.subscribers == %{subscriber_id => required_half_edge}

    assert subpattern_state.neighbor_answers == %{
             {"write_event", answering_node_id} => answer_satisfied?
           }
  end

  test "node ignores standing-query match notifications" do
    node_id = NodeId.from_values(["m4b-node-match", System.unique_integer([:positive])])
    _snapshot_from_init = NodeRouter.get_node_snapshot(node_id)

    :ok = NodeRouter.send_to_node(node_id, {:standing_query_matched, "exfiltration", node_id})
    Testing.wait_for_quiescence()

    snapshot = NodeRouter.get_node_snapshot(node_id)

    assert snapshot.standing_query_states == %{}
  end

  test "node ignores answers for unknown standing queries" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(standing_query)

    node_id = NodeId.from_values(["m4b-node-unknown-sq", System.unique_integer([:positive])])
    answering_node_id = NodeId.from_values(["m4b-answering", System.unique_integer([:positive])])
    _snapshot_from_init = NodeRouter.get_node_snapshot(node_id)

    :ok =
      NodeRouter.send_to_node(
        node_id,
        {:subpattern_answer_changed, "unknown-query", "write_event", answering_node_id, true}
      )

    Testing.wait_for_quiescence()

    snapshot = NodeRouter.get_node_snapshot(node_id)
    subpattern_state = Map.fetch!(snapshot.standing_query_states, {"exfiltration", "file"})

    assert subpattern_state.neighbor_answers == %{}
  end

  test "node ignores answers for the root subpattern" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(standing_query)

    node_id = NodeId.from_values(["m4b-node-root-answer", System.unique_integer([:positive])])
    answering_node_id = NodeId.from_values(["m4b-answering", System.unique_integer([:positive])])
    _snapshot_from_init = NodeRouter.get_node_snapshot(node_id)

    # The root has no parent subpattern, so there is nowhere to record this answer;
    # root matches are reported to the manager instead.
    :ok =
      NodeRouter.send_to_node(
        node_id,
        {:subpattern_answer_changed, "exfiltration", "file", answering_node_id, true}
      )

    Testing.wait_for_quiescence()

    snapshot = NodeRouter.get_node_snapshot(node_id)
    subpattern_state = Map.fetch!(snapshot.standing_query_states, {"exfiltration", "file"})

    assert subpattern_state.neighbor_answers == %{}
  end

  test "registering the same standing query twice is idempotent" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(standing_query)

    node_id = NodeId.from_values(["m4b-node-idempotent", System.unique_integer([:positive])])
    _snapshot_from_init = NodeRouter.get_node_snapshot(node_id)

    :ok = NodeRouter.send_to_node(node_id, {:register_standing_query, standing_query})
    :ok = NodeRouter.send_to_node(node_id, {:register_standing_query, standing_query})
    Testing.wait_for_quiescence()

    snapshot = NodeRouter.get_node_snapshot(node_id)
    subpattern_state = Map.fetch!(snapshot.standing_query_states, {"exfiltration", "file"})

    assert %SubpatternState{} = subpattern_state
    assert subpattern_state.subscribers == %{}
    assert subpattern_state.neighbor_answers == %{}
    assert map_size(snapshot.standing_query_states) == 1
  end
end
