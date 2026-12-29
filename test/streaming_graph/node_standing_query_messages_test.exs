defmodule StreamingGraph.NodeStandingQueryMessagesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.NodeSubpattern
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry, as: StandingQueryRegistry
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.SubpatternState
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("node-standing-query-messages-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "node init records root participation for registered standing queries" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(@graph_id, standing_query)

    node_id = NodeId.from_values(["m4b-node-init", System.unique_integer([:positive])])

    snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert %SubpatternState{} =
             Map.fetch!(snapshot.standing_query_states, %SubpatternReference{
               standing_query_id: "exfiltration",
               subpattern_id: "file"
             })
  end

  test "node with no registered standing queries has no standing-query state" do
    node_id = NodeId.from_values(["m4b-node-no-sq", System.unique_integer([:positive])])

    snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert snapshot.standing_query_states == %{}

    refute Map.has_key?(snapshot.standing_query_states, %SubpatternReference{
             standing_query_id: "exfiltration",
             subpattern_id: "file"
           })
  end

  test "root node records its manager subscription and child answers" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(@graph_id, standing_query)

    root_id = NodeId.from_values(["m4b-root", System.unique_integer([:positive])])
    # The manager subscribes to the root subpattern and requires no reciprocal edge.
    subscriber_id = :standing_query_manager

    answering_node_id =
      NodeId.from_values(["m4b-write-event", System.unique_integer([:positive])])

    # The node started after this query was put in the registry, so init already
    # recorded root participation for it.
    _snapshot_from_init = NodeRouter.get_node_snapshot(@graph_id, root_id)

    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        root_id,
        {:subscribe_to_subpattern, "exfiltration", "file", subscriber_id, nil}
      )

    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        root_id,
        {:subpattern_answer_changed, "exfiltration", "write_event", answering_node_id, true}
      )

    Testing.wait_for_quiescence(@graph_id)

    snapshot = NodeRouter.get_node_snapshot(@graph_id, root_id)

    subpattern_state =
      Map.fetch!(snapshot.standing_query_states, %SubpatternReference{
        standing_query_id: "exfiltration",
        subpattern_id: "file"
      })

    assert subpattern_state.subscribers == %{subscriber_id => nil}

    assert subpattern_state.answers_received == %{
             %NodeSubpattern{subpattern_id: "write_event", node_id: answering_node_id} => true
           }
  end

  test "child node records a subscription with the reciprocal half-edge" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(@graph_id, standing_query)

    child_id = NodeId.from_values(["m4b-write-event", System.unique_integer([:positive])])
    # The root `file` node asks the child about the `write_event` subpattern and
    # requires the child to hold the reciprocal outgoing edge back to the root.
    parent_id = NodeId.from_values(["m4b-root", System.unique_integer([:positive])])
    required_half_edge = {:outgoing, "EVENT", parent_id}

    _snapshot_from_init = NodeRouter.get_node_snapshot(@graph_id, child_id)

    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        child_id,
        {:subscribe_to_subpattern, "exfiltration", "write_event", parent_id, required_half_edge}
      )

    Testing.wait_for_quiescence(@graph_id)

    snapshot = NodeRouter.get_node_snapshot(@graph_id, child_id)

    subpattern_state =
      Map.fetch!(snapshot.standing_query_states, %SubpatternReference{
        standing_query_id: "exfiltration",
        subpattern_id: "write_event"
      })

    assert subpattern_state.subscribers == %{parent_id => required_half_edge}
  end

  # Issue #45: decide whether a match notification should clean up/retract the
  # subpattern state on the answering node. `:standing_query_matched` is
  # manager-facing (docs/ARCHITECTURE.md §8.4); nodes only log it as a bug for now.
  test "node logs and ignores standing-query match notifications" do
    node_id = NodeId.from_values(["m4b-node-match", System.unique_integer([:positive])])
    _snapshot_from_init = NodeRouter.get_node_snapshot(@graph_id, node_id)

    log =
      capture_log(fn ->
        :ok =
          NodeRouter.send_to_node(
            @graph_id,
            node_id,
            {:standing_query_matched, "exfiltration", node_id}
          )

        Testing.wait_for_quiescence(@graph_id)
      end)

    assert log =~ "received manager-facing standing-query match notification"

    snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert snapshot.standing_query_states == %{}
  end

  test "node ignores answers for unknown standing queries" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(@graph_id, standing_query)

    node_id = NodeId.from_values(["m4b-node-unknown-sq", System.unique_integer([:positive])])
    answering_node_id = NodeId.from_values(["m4b-answering", System.unique_integer([:positive])])
    _snapshot_from_init = NodeRouter.get_node_snapshot(@graph_id, node_id)

    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        node_id,
        {:subpattern_answer_changed, "unknown-query", "write_event", answering_node_id, true}
      )

    Testing.wait_for_quiescence(@graph_id)

    snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    subpattern_state =
      Map.fetch!(snapshot.standing_query_states, %SubpatternReference{
        standing_query_id: "exfiltration",
        subpattern_id: "file"
      })

    assert subpattern_state.answers_received == %{}
  end

  test "node ignores answers for the root subpattern" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(@graph_id, standing_query)

    node_id = NodeId.from_values(["m4b-node-root-answer", System.unique_integer([:positive])])
    answering_node_id = NodeId.from_values(["m4b-answering", System.unique_integer([:positive])])
    _snapshot_from_init = NodeRouter.get_node_snapshot(@graph_id, node_id)

    # The root has no parent subpattern, so there is nowhere to record this answer;
    # root matches are reported to the manager instead.
    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        node_id,
        {:subpattern_answer_changed, "exfiltration", "file", answering_node_id, true}
      )

    Testing.wait_for_quiescence(@graph_id)

    snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    subpattern_state =
      Map.fetch!(snapshot.standing_query_states, %SubpatternReference{
        standing_query_id: "exfiltration",
        subpattern_id: "file"
      })

    assert subpattern_state.answers_received == %{}
  end

  test "registering the same standing query twice is idempotent" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(@graph_id, standing_query)

    node_id = NodeId.from_values(["m4b-node-idempotent", System.unique_integer([:positive])])
    _snapshot_from_init = NodeRouter.get_node_snapshot(@graph_id, node_id)

    :ok = NodeRouter.send_to_node(@graph_id, node_id, {:register_standing_query, standing_query})
    :ok = NodeRouter.send_to_node(@graph_id, node_id, {:register_standing_query, standing_query})
    Testing.wait_for_quiescence(@graph_id)

    snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    subpattern_state =
      Map.fetch!(snapshot.standing_query_states, %SubpatternReference{
        standing_query_id: "exfiltration",
        subpattern_id: "file"
      })

    assert %SubpatternState{} = subpattern_state
    # Root registration subscribes the StandingQueryManager with no half-edge
    # requirement, which is what the nil value means.
    assert subpattern_state.subscribers == %{:standing_query_manager => nil}
    assert subpattern_state.answers_received == %{}
    assert map_size(snapshot.standing_query_states) == 1
  end
end
