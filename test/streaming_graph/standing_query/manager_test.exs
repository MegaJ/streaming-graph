defmodule StreamingGraph.StandingQuery.ManagerTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.Testing

  setup do
    Registry.clear()
    :ok
  end

  test "register stores query and broadcasts to live nodes" do
    node_id = NodeId.from_values(["m4-manager-broadcast", System.unique_integer([:positive])])
    :ok = NodeRouter.send_to_node(node_id, {:set_property, "name", "before"})
    Testing.wait_for_quiescence()

    standing_query = Patterns.exfiltration()
    assert {:ok, "exfiltration"} == Manager.register(standing_query)
    assert {:ok, standing_query} == Registry.get("exfiltration")

    Testing.wait_for_quiescence()
    # Broadcast delivery is observable as quiesced traffic; message handling is
    # implemented in slice B. The node must remain alive.
    assert %{node_id: ^node_id} = NodeRouter.get_node_snapshot(node_id)
  end
end
