defmodule StreamingGraph.StandingQuery.ManagerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.StandingQuery.Subpattern
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.Testing

  @default_graph_id StreamingGraph.default_graph_id()

  setup do
    Registry.clear()
    Manager.clear(@default_graph_id)
    assert :ok = Testing.clear_live_nodes()

    on_exit(fn ->
      Registry.clear()
      Manager.clear(@default_graph_id)
      assert :ok = Testing.clear_live_nodes()
    end)

    :ok
  end

  test "register stores query and broadcasts to live nodes" do
    node_id = NodeId.from_values(["m4-manager-broadcast", System.unique_integer([:positive])])
    :ok = NodeRouter.send_to_node(node_id, {:set_property, "name", "before"})
    Testing.wait_for_quiescence(@default_graph_id)

    standing_query = Patterns.exfiltration()
    assert {:ok, "exfiltration"} == Manager.register(@default_graph_id, standing_query)
    assert {:ok, standing_query} == Registry.get("exfiltration")

    Testing.wait_for_quiescence(@default_graph_id)
    snapshot = NodeRouter.get_node_snapshot(node_id)
    assert %{node_id: ^node_id} = snapshot

    assert Map.has_key?(snapshot.standing_query_states, %SubpatternReference{
             standing_query_id: "exfiltration",
             subpattern_id: "file"
           })
  end

  test "notify_match invokes on_match callback and records matches" do
    test_pid = self()
    root_id = NodeId.from_values(["m4-manager-match", System.unique_integer([:positive])])
    standing_query = Patterns.exfiltration()

    assert {:ok, "exfiltration"} ==
             Manager.register(@default_graph_id, standing_query,
               on_match: fn match -> send(test_pid, {:matched, match}) end
             )

    :ok = Manager.notify_match(@default_graph_id, "exfiltration", root_id)
    assert_receive {:matched, %{"fileId" => ^root_id}}, 1_000
    assert :ok = Testing.wait_for_quiescence(@default_graph_id)

    assert Manager.matches(@default_graph_id, "exfiltration") == [%{"fileId" => root_id}]
    assert Manager.matched_node_ids(@default_graph_id, "exfiltration") == MapSet.new([root_id])
    assert 0 == InFlightCounter.read()
  end

  test "notify_match records multiple false -> true emissions for the same root" do
    test_pid = self()
    root_id = NodeId.from_values(["m4-manager-reemit", System.unique_integer([:positive])])

    standing_query = %StandingQuery{
      standing_query_id: "reemit-test",
      name: "reemit-test",
      root_subpattern_id: "root",
      result_name: "rootId",
      subpatterns: %{
        "root" => %Subpattern{
          subpattern_id: "root",
          local_predicates: [{:has_label, "ReemitTarget"}],
          child_requirements: []
        }
      },
      parent_subpattern_ids: %{}
    }

    assert {:ok, "reemit-test"} ==
             Manager.register(@default_graph_id, standing_query,
               on_match: fn match -> send(test_pid, {:matched, match}) end
             )

    :ok = Manager.notify_match(@default_graph_id, "reemit-test", root_id)
    :ok = Manager.notify_match(@default_graph_id, "reemit-test", root_id)
    assert_receive {:matched, %{"rootId" => ^root_id}}, 1_000
    assert_receive {:matched, %{"rootId" => ^root_id}}, 1_000
    assert :ok = Testing.wait_for_quiescence(@default_graph_id)

    assert Manager.matches(@default_graph_id, "reemit-test") == [
             %{"rootId" => root_id},
             %{"rootId" => root_id}
           ]

    assert Manager.matched_node_ids(@default_graph_id, "reemit-test") == MapSet.new([root_id])
  end

  test "matched_node_ids stays in sync with recorded match rows" do
    first_root_id = NodeId.from_values(["m4-manager-sync-a", System.unique_integer([:positive])])
    second_root_id = NodeId.from_values(["m4-manager-sync-b", System.unique_integer([:positive])])

    assert {:ok, "exfiltration"} == Manager.register(@default_graph_id, Patterns.exfiltration())

    :ok = Manager.notify_match(@default_graph_id, "exfiltration", first_root_id)
    :ok = Manager.notify_match(@default_graph_id, "exfiltration", second_root_id)
    :ok = Manager.notify_match(@default_graph_id, "exfiltration", first_root_id)
    assert :ok = Testing.wait_for_quiescence(@default_graph_id)

    match_rows = Manager.matches(@default_graph_id, "exfiltration")

    assert match_rows == [
             %{"fileId" => first_root_id},
             %{"fileId" => second_root_id},
             %{"fileId" => first_root_id}
           ]

    assert Manager.matched_node_ids(@default_graph_id, "exfiltration") ==
             MapSet.new([first_root_id, second_root_id])

    :ok = Manager.clear(@default_graph_id)
    assert Manager.matches(@default_graph_id, "exfiltration") == []
    assert Manager.matched_node_ids(@default_graph_id, "exfiltration") == MapSet.new()
  end

  test "register rejects non-1-arity on_match and supports default nil callback" do
    standing_query = Patterns.exfiltration()

    assert_raise ArgumentError, fn ->
      Manager.register(@default_graph_id, standing_query, on_match: :not_a_function)
    end

    root_id = NodeId.from_values(["m4-manager-nil-cb", System.unique_integer([:positive])])
    assert {:ok, "exfiltration"} == Manager.register(@default_graph_id, standing_query)
    :ok = Manager.notify_match(@default_graph_id, "exfiltration", root_id)
    assert :ok = Testing.wait_for_quiescence(@default_graph_id)
    assert Manager.matches(@default_graph_id, "exfiltration") == [%{"fileId" => root_id}]
  end

  test "notify_match handles unknown standing queries and callback errors safely" do
    root_id = NodeId.from_values(["m4-manager-error", System.unique_integer([:positive])])
    standing_query = Patterns.exfiltration()

    assert {:ok, "exfiltration"} ==
             Manager.register(@default_graph_id, standing_query,
               on_match: fn _match -> raise "boom" end
             )

    log =
      capture_log(fn ->
        :ok = Manager.notify_match(@default_graph_id, "exfiltration", root_id)
        :ok = Manager.notify_match(@default_graph_id, "missing-query", root_id)
        assert :ok = Testing.wait_for_quiescence(@default_graph_id)
      end)

    assert log =~ "callback failed"
    assert log =~ "unknown standing query"
    assert 0 == InFlightCounter.read()
    assert Manager.matched_node_ids(@default_graph_id, "exfiltration") == MapSet.new([root_id])
  end
end
