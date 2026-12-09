defmodule StreamingGraph.StandingQuery.IncrementalDeliveryTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.StandingQuery.Subpattern
  alias StreamingGraph.Testing

  @event_edge_type "EVENT"

  setup do
    Registry.clear()
    Manager.clear()

    on_exit(fn ->
      Registry.clear()
      Manager.clear()
    end)

    :ok
  end

  test "matches planted exfiltration sequence when query is registered before writes" do
    test_pid = self()
    run_id = System.unique_integer([:positive])
    standing_query = Patterns.exfiltration()

    assert {:ok, "exfiltration"} ==
             Manager.register(standing_query,
               on_match: fn match_row -> send(test_pid, {:exfil_match, match_row}) end
             )

    planted_file_id = write_exfiltration_fixture_graph(run_id)
    assert :ok = Testing.wait_for_quiescence()

    assert_receive {:exfil_match, %{"fileId" => ^planted_file_id}}, 1_000
    refute_receive {:exfil_match, _other}, 50

    assert Manager.matched_node_ids("exfiltration") == MapSet.new([planted_file_id])
    assert 0 == InFlightCounter.read()
  end

  test "matches planted exfiltration sequence when query is registered after writes" do
    test_pid = self()
    run_id = System.unique_integer([:positive])

    planted_file_id = write_exfiltration_fixture_graph(run_id)
    assert :ok = Testing.wait_for_quiescence()

    assert {:ok, "exfiltration"} ==
             Manager.register(Patterns.exfiltration(),
               on_match: fn match_row -> send(test_pid, {:exfil_match, match_row}) end
             )

    assert :ok = Testing.wait_for_quiescence()

    assert_receive {:exfil_match, %{"fileId" => ^planted_file_id}}, 1_000
    refute_receive {:exfil_match, _other}, 50
    assert Manager.matched_node_ids("exfiltration") == MapSet.new([planted_file_id])
  end

  test "enforces half-edge timing rule when reciprocal half-edge arrives last" do
    test_pid = self()
    run_id = System.unique_integer([:positive])
    file_id = node_id(run_id, "timing_file")
    write_id = node_id(run_id, "timing_write")
    read_id = node_id(run_id, "timing_read")
    delete_id = node_id(run_id, "timing_delete")
    process_id = node_id(run_id, "timing_process")
    send_id = node_id(run_id, "timing_send")

    assert {:ok, "exfiltration"} ==
             Manager.register(Patterns.exfiltration(),
               on_match: fn match_row -> send(test_pid, {:timing_match, match_row}) end
             )

    # Set up properties and full edges for write, read, and process->send,
    # plus only ONE half-edge between process and delete (delete holds :incoming,
    # process does NOT yet hold :outgoing back to delete).
    NodeRouter.create_edge(write_id, @event_edge_type, file_id)
    NodeRouter.create_edge(read_id, @event_edge_type, file_id)
    NodeRouter.create_edge(delete_id, @event_edge_type, file_id)
    NodeRouter.create_edge(process_id, @event_edge_type, send_id)

    NodeRouter.send_to_node(write_id, {:set_property, "type", "WRITE"})
    NodeRouter.send_to_node(read_id, {:set_property, "type", "READ"})
    NodeRouter.send_to_node(delete_id, {:set_property, "type", "DELETE"})
    NodeRouter.send_to_node(send_id, {:set_property, "type", "SEND"})

    NodeRouter.send_to_node(
      delete_id,
      {:add_half_edge, {:incoming, @event_edge_type, process_id}}
    )

    assert :ok = Testing.wait_for_quiescence()
    refute_receive {:timing_match, _}, 50
    assert Manager.matched_node_ids("exfiltration") == MapSet.new()

    # Now deliver the missing reciprocal half-edge on process_id.
    NodeRouter.send_to_node(
      process_id,
      {:add_half_edge, {:outgoing, @event_edge_type, delete_id}}
    )

    assert :ok = Testing.wait_for_quiescence()
    assert_receive {:timing_match, %{"fileId" => ^file_id}}, 1_000
    assert Manager.matched_node_ids("exfiltration") == MapSet.new([file_id])
  end

  test "duplicate and no-op writes produce no duplicate match or cascade" do
    test_pid = self()
    run_id = System.unique_integer([:positive])

    assert {:ok, "exfiltration"} ==
             Manager.register(Patterns.exfiltration(),
               on_match: fn match_row -> send(test_pid, {:dup_match, match_row}) end
             )

    planted_file_id = write_exfiltration_fixture_graph(run_id)
    assert :ok = Testing.wait_for_quiescence()
    assert_receive {:dup_match, %{"fileId" => ^planted_file_id}}, 1_000

    # Replay duplicate writes via both cast and call batch APIs.
    delete_id = node_id(run_id, "planted_delete_event")
    NodeRouter.send_to_node(delete_id, {:set_property, "type", "DELETE"})
    NodeRouter.create_edge(delete_id, @event_edge_type, planted_file_id)

    :ok =
      NodeRouter.apply_write_operations(delete_id, [
        {:set_property, "type", "DELETE"},
        {:add_label, "EndpointEvent"}
      ])

    assert :ok = Testing.wait_for_quiescence()
    refute_receive {:dup_match, _}, 50
    assert Manager.matches("exfiltration") == [%{"fileId" => planted_file_id}]
  end

  test "node started after query registration evaluates root on init" do
    test_pid = self()
    run_id = System.unique_integer([:positive])

    empty_root_query = %StandingQuery{
      standing_query_id: "any-node-#{run_id}",
      name: "any-node",
      root_subpattern_id: "root",
      result_name: "nodeId",
      subpatterns: %{
        "root" => %Subpattern{
          subpattern_id: "root",
          local_predicates: [],
          child_requirements: []
        }
      },
      parent_subpattern_ids: %{}
    }

    assert {:ok, query_id} =
             Manager.register(empty_root_query,
               on_match: fn match_row -> send(test_pid, {:init_match, match_row}) end
             )

    new_node_id = node_id(run_id, "fresh-node")
    snapshot = NodeRouter.get_node_snapshot(new_node_id)

    assert_receive {:init_match, %{"nodeId" => ^new_node_id}}, 1_000
    assert :ok = Testing.wait_for_quiescence()
    assert MapSet.member?(Manager.matched_node_ids(query_id), new_node_id)

    assert snapshot.standing_query_states[{query_id, "root"}].last_answers_sent == %{
             :standing_query_manager => true
           }
  end

  test "supports self-loop edges in standing-query evaluation" do
    test_pid = self()
    run_id = System.unique_integer([:positive])
    self_node_id = node_id(run_id, "self-loop")

    self_loop_query = %StandingQuery{
      standing_query_id: "self-loop-#{run_id}",
      name: "self-loop",
      root_subpattern_id: "root",
      result_name: "nodeId",
      subpatterns: %{
        "root" => %Subpattern{
          subpattern_id: "root",
          local_predicates: [{:has_label, "Loop"}],
          child_requirements: [
            %StandingQuery.ChildSubpatternRequirement{
              direction: :outgoing,
              edge_type: "LOOP",
              child_subpattern_id: "child"
            }
          ]
        },
        "child" => %Subpattern{
          subpattern_id: "child",
          local_predicates: [{:property_equals, "active", true}],
          child_requirements: []
        }
      },
      parent_subpattern_ids: %{"child" => "root"}
    }

    assert {:ok, query_id} =
             Manager.register(self_loop_query,
               on_match: fn match_row -> send(test_pid, {:loop_match, match_row}) end
             )

    :ok =
      NodeRouter.apply_write_operations(self_node_id, [
        {:add_label, "Loop"},
        {:set_property, "active", true}
      ])

    :ok = NodeRouter.create_edge(self_node_id, "LOOP", self_node_id)
    assert :ok = Testing.wait_for_quiescence()

    assert_receive {:loop_match, %{"nodeId" => ^self_node_id}}, 1_000
    assert Manager.matched_node_ids(query_id) == MapSet.new([self_node_id])
  end

  test "subscribing after node already matches immediately answers once and ignores duplicate subscriptions" do
    run_id = System.unique_integer([:positive])
    standing_query = Patterns.exfiltration()
    assert :ok = Registry.put(standing_query)

    child_id = node_id(run_id, "late_sub_child")
    parent_id = node_id(run_id, "late_sub_parent")
    required_half_edge = {:outgoing, @event_edge_type, parent_id}

    :ok =
      NodeRouter.apply_write_operations(child_id, [
        {:set_property, "type", "WRITE"},
        {:add_half_edge, required_half_edge}
      ])

    # Pre-seed parent with root participation so it exists without holding the edge to child.
    _parent_snapshot = NodeRouter.get_node_snapshot(parent_id)

    :ok =
      NodeRouter.send_to_node(
        child_id,
        {:subscribe_to_subpattern, "exfiltration", "write_event", parent_id, required_half_edge}
      )

    assert :ok = Testing.wait_for_quiescence()

    parent_snapshot = NodeRouter.get_node_snapshot(parent_id)

    assert parent_snapshot.standing_query_states[{"exfiltration", "file"}].neighbor_answers == %{
             {"write_event", child_id} => true
           }

    # Duplicate subscription with same required half-edge leaves last_answers_sent intact.
    :ok =
      NodeRouter.send_to_node(
        child_id,
        {:subscribe_to_subpattern, "exfiltration", "write_event", parent_id, required_half_edge}
      )

    assert :ok = Testing.wait_for_quiescence()

    child_snapshot = NodeRouter.get_node_snapshot(child_id)

    assert child_snapshot.standing_query_states[{"exfiltration", "write_event"}].last_answers_sent ==
             %{parent_id => true}
  end

  defp write_exfiltration_fixture_graph(run_id) do
    planted_file_id = node_id(run_id, "planted_file")

    # Planted exfiltration chain.
    write_node(run_id, "planted_file", %{"path" => "/exfil/planted.txt"}, ["File"])
    write_node(run_id, "planted_write_event", %{"type" => "WRITE"}, ["EndpointEvent"])
    write_node(run_id, "planted_read_event", %{"type" => "READ"}, ["EndpointEvent"])
    write_node(run_id, "planted_delete_event", %{"type" => "DELETE"}, ["EndpointEvent"])
    write_node(run_id, "planted_process", %{"pid" => 4242}, ["Process"])
    write_node(run_id, "planted_send_event", %{"type" => "SEND"}, ["EndpointEvent"])

    connect(run_id, "planted_write_event", "planted_file")
    connect(run_id, "planted_read_event", "planted_file")
    connect(run_id, "planted_delete_event", "planted_file")
    connect(run_id, "planted_process", "planted_delete_event")
    connect(run_id, "planted_process", "planted_send_event")

    # Benign look-alike 1: written and read, never deleted.
    write_node(run_id, "benign_file", %{"path" => "/data/benign.txt"}, ["File"])
    write_node(run_id, "benign_write_event", %{"type" => "WRITE"}, ["EndpointEvent"])
    write_node(run_id, "benign_read_event", %{"type" => "READ"}, ["EndpointEvent"])
    connect(run_id, "benign_write_event", "benign_file")
    connect(run_id, "benign_read_event", "benign_file")

    # Benign look-alike 2: deleted, but deleting process never sends.
    write_node(run_id, "no_send_file", %{"path" => "/data/no-send.txt"}, ["File"])
    write_node(run_id, "no_send_write_event", %{"type" => "WRITE"}, ["EndpointEvent"])
    write_node(run_id, "no_send_read_event", %{"type" => "READ"}, ["EndpointEvent"])
    write_node(run_id, "no_send_delete_event", %{"type" => "DELETE"}, ["EndpointEvent"])
    write_node(run_id, "no_send_process", %{"pid" => 11}, ["Process"])
    connect(run_id, "no_send_write_event", "no_send_file")
    connect(run_id, "no_send_read_event", "no_send_file")
    connect(run_id, "no_send_delete_event", "no_send_file")
    connect(run_id, "no_send_process", "no_send_delete_event")

    # Benign look-alike 3: different process sends.
    write_node(run_id, "split_file", %{"path" => "/data/split.txt"}, ["File"])
    write_node(run_id, "split_write_event", %{"type" => "WRITE"}, ["EndpointEvent"])
    write_node(run_id, "split_read_event", %{"type" => "READ"}, ["EndpointEvent"])
    write_node(run_id, "split_delete_event", %{"type" => "DELETE"}, ["EndpointEvent"])
    write_node(run_id, "split_deleter", %{"pid" => 12}, ["Process"])
    write_node(run_id, "split_sender", %{"pid" => 13}, ["Process"])
    write_node(run_id, "split_send_event", %{"type" => "SEND"}, ["EndpointEvent"])
    connect(run_id, "split_write_event", "split_file")
    connect(run_id, "split_read_event", "split_file")
    connect(run_id, "split_delete_event", "split_file")
    connect(run_id, "split_deleter", "split_delete_event")
    connect(run_id, "split_sender", "split_send_event")

    planted_file_id
  end

  defp write_node(run_id, name, properties, labels) do
    property_ops = Enum.map(properties, fn {key, value} -> {:set_property, key, value} end)
    label_ops = Enum.map(labels, fn label -> {:add_label, label} end)
    :ok = NodeRouter.apply_write_operations(node_id(run_id, name), property_ops ++ label_ops)
  end

  defp connect(run_id, source_name, target_name) do
    :ok =
      NodeRouter.create_edge(
        node_id(run_id, source_name),
        @event_edge_type,
        node_id(run_id, target_name)
      )
  end

  defp node_id(run_id, name), do: NodeId.from_values(["incremental-delivery", run_id, name])
end
