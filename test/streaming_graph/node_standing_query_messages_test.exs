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

  test "node handles standing-query registration, subscription, and answer messages" do
    standing_query = Patterns.exfiltration()
    :ok = StandingQueryRegistry.put(standing_query)

    node_id = NodeId.from_values(["m4b-node-messages", System.unique_integer([:positive])])
    subscriber_id = NodeId.from_values(["m4b-subscriber", System.unique_integer([:positive])])
    answering_node_id = NodeId.from_values(["m4b-answering", System.unique_integer([:positive])])

    :ok = NodeRouter.send_to_node(node_id, {:register_standing_query, standing_query})

    :ok =
      NodeRouter.send_to_node(
        node_id,
        {:subscribe_to_subpattern, "exfiltration", "file", subscriber_id,
         {:outgoing, "EVENT", node_id}}
      )

    :ok =
      NodeRouter.send_to_node(
        node_id,
        {:subpattern_answer_changed, "exfiltration", "write_event", answering_node_id, true}
      )

    Testing.wait_for_quiescence()

    snapshot = NodeRouter.get_node_snapshot(node_id)
    subpattern_state = Map.fetch!(snapshot.standing_query_states, {"exfiltration", "file"})

    assert subpattern_state.subscribers == %{subscriber_id => {:outgoing, "EVENT", node_id}}

    assert subpattern_state.neighbor_answers == %{
             {"write_event", answering_node_id} => true
           }
  end
end
