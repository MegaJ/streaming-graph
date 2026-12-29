defmodule StreamingGraph.StandingQuery.IncrementalDeliveryTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.NodeSubpattern
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.StandingQuery.Subpattern
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("incremental-delivery-test")

  @event_edge_type "EVENT"

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "matches planted exfiltration sequence when query is registered before writes" do
    test_pid = self()
    run_id = System.unique_integer([:positive])
    standing_query = Patterns.exfiltration()

    assert {:ok, "exfiltration"} ==
             Manager.register(@graph_id, standing_query,
               on_match: fn match -> send(test_pid, {:exfil_match, match}) end
             )

    planted_file_id = write_exfiltration_fixture_graph(run_id)
    assert :ok = Testing.wait_for_quiescence(@graph_id)

    assert_receive {:exfil_match, %{"fileId" => ^planted_file_id}}, 1_000
    refute_receive {:exfil_match, _other}, 50

    assert Manager.matched_node_ids(@graph_id, "exfiltration") ==
             MapSet.new([planted_file_id])

    assert 0 == InFlightCounter.read(@graph_id)
  end

  test "matches planted exfiltration sequence when query is registered after writes" do
    test_pid = self()
    run_id = System.unique_integer([:positive])

    planted_file_id = write_exfiltration_fixture_graph(run_id)
    assert :ok = Testing.wait_for_quiescence(@graph_id)

    assert {:ok, "exfiltration"} ==
             Manager.register(@graph_id, Patterns.exfiltration(),
               on_match: fn match -> send(test_pid, {:exfil_match, match}) end
             )

    assert :ok = Testing.wait_for_quiescence(@graph_id)

    assert_receive {:exfil_match, %{"fileId" => ^planted_file_id}}, 1_000
    refute_receive {:exfil_match, _other}, 50

    assert Manager.matched_node_ids(@graph_id, "exfiltration") ==
             MapSet.new([planted_file_id])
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
             Manager.register(@graph_id, Patterns.exfiltration(),
               on_match: fn match -> send(test_pid, {:timing_match, match}) end
             )

    # Set up properties and full edges for write, read, and process->send,
    # plus only ONE half-edge between process and delete (delete holds :incoming,
    # process does NOT yet hold :outgoing back to delete).
    NodeRouter.apply_edge(@graph_id, {write_id, @event_edge_type, file_id})
    NodeRouter.apply_edge(@graph_id, {read_id, @event_edge_type, file_id})
    NodeRouter.apply_edge(@graph_id, {delete_id, @event_edge_type, file_id})
    NodeRouter.apply_edge(@graph_id, {process_id, @event_edge_type, send_id})

    NodeRouter.send_to_node(@graph_id, write_id, {:set_property, "type", "WRITE"})
    NodeRouter.send_to_node(@graph_id, read_id, {:set_property, "type", "READ"})
    NodeRouter.send_to_node(@graph_id, delete_id, {:set_property, "type", "DELETE"})
    NodeRouter.send_to_node(@graph_id, send_id, {:set_property, "type", "SEND"})

    NodeRouter.send_to_node(
      @graph_id,
      delete_id,
      {:add_half_edge, {:incoming, @event_edge_type, process_id}}
    )

    assert :ok = Testing.wait_for_quiescence(@graph_id)
    refute_receive {:timing_match, _}, 50
    assert Manager.matched_node_ids(@graph_id, "exfiltration") == MapSet.new()

    # Now deliver the missing reciprocal half-edge on process_id.
    NodeRouter.send_to_node(
      @graph_id,
      process_id,
      {:add_half_edge, {:outgoing, @event_edge_type, delete_id}}
    )

    assert :ok = Testing.wait_for_quiescence(@graph_id)
    assert_receive {:timing_match, %{"fileId" => ^file_id}}, 1_000
    assert Manager.matched_node_ids(@graph_id, "exfiltration") == MapSet.new([file_id])
  end

  test "duplicate and no-op writes produce no duplicate match or cascade" do
    test_pid = self()
    run_id = System.unique_integer([:positive])

    assert {:ok, "exfiltration"} ==
             Manager.register(@graph_id, Patterns.exfiltration(),
               on_match: fn match -> send(test_pid, {:dup_match, match}) end
             )

    planted_file_id = write_exfiltration_fixture_graph(run_id)
    assert :ok = Testing.wait_for_quiescence(@graph_id)
    assert_receive {:dup_match, %{"fileId" => ^planted_file_id}}, 1_000

    # Replay duplicate writes via both cast and call batch APIs.
    delete_id = node_id(run_id, "planted_delete_event")
    NodeRouter.send_to_node(@graph_id, delete_id, {:set_property, "type", "DELETE"})
    NodeRouter.apply_edge(@graph_id, {delete_id, @event_edge_type, planted_file_id})

    :ok =
      NodeRouter.apply_write_operations(@graph_id, delete_id, [
        {:set_property, "type", "DELETE"},
        {:add_label, "EndpointEvent"}
      ])

    assert :ok = Testing.wait_for_quiescence(@graph_id)
    refute_receive {:dup_match, _}, 50
    assert Manager.matches(@graph_id, "exfiltration") == [%{"fileId" => planted_file_id}]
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
             Manager.register(@graph_id, empty_root_query,
               on_match: fn match -> send(test_pid, {:init_match, match}) end
             )

    new_node_id = node_id(run_id, "fresh-node")
    snapshot = NodeRouter.get_node_snapshot(@graph_id, new_node_id)

    assert_receive {:init_match, %{"nodeId" => ^new_node_id}}, 1_000
    assert :ok = Testing.wait_for_quiescence(@graph_id)
    assert MapSet.member?(Manager.matched_node_ids(@graph_id, query_id), new_node_id)

    assert snapshot.standing_query_states[
             %SubpatternReference{standing_query_id: query_id, subpattern_id: "root"}
           ].last_answers_sent == %{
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
             Manager.register(@graph_id, self_loop_query,
               on_match: fn match -> send(test_pid, {:loop_match, match}) end
             )

    :ok =
      NodeRouter.apply_write_operations(@graph_id, self_node_id, [
        {:add_label, "Loop"},
        {:set_property, "active", true}
      ])

    :ok = NodeRouter.apply_edge(@graph_id, {self_node_id, "LOOP", self_node_id})
    assert :ok = Testing.wait_for_quiescence(@graph_id)

    assert_receive {:loop_match, %{"nodeId" => ^self_node_id}}, 1_000
    assert Manager.matched_node_ids(@graph_id, query_id) == MapSet.new([self_node_id])
  end

  test "subscribing after node already matches immediately answers once and ignores duplicate subscriptions" do
    run_id = System.unique_integer([:positive])
    standing_query = Patterns.exfiltration()
    assert :ok = Registry.put(@graph_id, standing_query)

    child_id = node_id(run_id, "late_sub_child")
    parent_id = node_id(run_id, "late_sub_parent")
    required_half_edge = {:outgoing, @event_edge_type, parent_id}

    :ok =
      NodeRouter.apply_write_operations(@graph_id, child_id, [
        {:set_property, "type", "WRITE"},
        {:add_half_edge, required_half_edge}
      ])

    # Pre-seed parent with root participation so it exists without holding the edge to child.
    _parent_snapshot = NodeRouter.get_node_snapshot(@graph_id, parent_id)

    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        child_id,
        {:subscribe_to_subpattern, "exfiltration", "write_event", parent_id, required_half_edge}
      )

    assert :ok = Testing.wait_for_quiescence(@graph_id)

    parent_snapshot = NodeRouter.get_node_snapshot(@graph_id, parent_id)

    assert parent_snapshot.standing_query_states[
             %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "file"}
           ].neighbors_by_answer == %{
             "write_event" => %{
               true => MapSet.new([child_id]),
               false => MapSet.new()
             }
           }

    # Duplicate subscription with same required half-edge leaves last_answers_sent intact.
    :ok =
      NodeRouter.send_to_node(
        @graph_id,
        child_id,
        {:subscribe_to_subpattern, "exfiltration", "write_event", parent_id, required_half_edge}
      )

    assert :ok = Testing.wait_for_quiescence(@graph_id)

    child_snapshot = NodeRouter.get_node_snapshot(@graph_id, child_id)

    assert child_snapshot.standing_query_states[
             %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "write_event"}
           ].last_answers_sent ==
             %{parent_id => true}
  end

  test "ignores benign look-alikes interleaved with malicious facts on shared nodes" do
    test_pid = self()
    run_id = System.unique_integer([:positive])

    assert {:ok, "exfiltration"} ==
             Manager.register(@graph_id, Patterns.exfiltration(),
               on_match: fn match -> send(test_pid, {:interleaved_match, match}) end
             )

    # Write benign and malicious facts in alternating order. The shared write
    # event points at both files, so both roots see the same child candidate.
    write_node(run_id, "mixed_malicious_file",
      properties: [{"path", "/exfil/mixed.txt"}],
      labels: ["File"]
    )

    write_node(run_id, "mixed_shared_write",
      properties: [{"type", "WRITE"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "mixed_benign_file",
      properties: [{"path", "/data/mixed.txt"}],
      labels: ["File"]
    )

    connect(run_id, "mixed_shared_write", "mixed_malicious_file")
    connect(run_id, "mixed_shared_write", "mixed_benign_file")

    write_node(run_id, "mixed_malicious_read",
      properties: [{"type", "READ"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "mixed_benign_read",
      properties: [{"type", "READ"}],
      labels: ["EndpointEvent"]
    )

    connect(run_id, "mixed_malicious_read", "mixed_malicious_file")
    connect(run_id, "mixed_benign_read", "mixed_benign_file")

    write_node(run_id, "mixed_malicious_delete",
      properties: [{"type", "DELETE"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "mixed_benign_delete",
      properties: [{"type", "DELETE"}],
      labels: ["EndpointEvent"]
    )

    connect(run_id, "mixed_malicious_delete", "mixed_malicious_file")
    connect(run_id, "mixed_benign_delete", "mixed_benign_file")

    write_node(run_id, "mixed_malicious_process",
      properties: [{"pid", 9001}],
      labels: ["Process"]
    )

    write_node(run_id, "mixed_benign_process", properties: [{"pid", 9002}], labels: ["Process"])

    write_node(run_id, "mixed_malicious_send",
      properties: [{"type", "SEND"}],
      labels: ["EndpointEvent"]
    )

    connect(run_id, "mixed_malicious_process", "mixed_malicious_delete")
    connect(run_id, "mixed_malicious_process", "mixed_malicious_send")
    connect(run_id, "mixed_benign_process", "mixed_benign_delete")

    assert :ok = Testing.wait_for_quiescence(@graph_id)

    malicious_file_id = node_id(run_id, "mixed_malicious_file")

    assert_receive {:interleaved_match, %{"fileId" => ^malicious_file_id}}, 1_000
    refute_receive {:interleaved_match, _other}, 50

    assert Manager.matched_node_ids(@graph_id, "exfiltration") ==
             MapSet.new([malicious_file_id])
  end

  test "subscriptions grow exactly as candidate neighbors arrive" do
    run_id = System.unique_integer([:positive])
    assert {:ok, "exfiltration"} == Manager.register(@graph_id, Patterns.exfiltration())

    file_id = node_id(run_id, "incremental_state_file")
    write_id = node_id(run_id, "incremental_state_write")
    read_id = node_id(run_id, "incremental_state_read")

    # The root participates immediately but has no neighbors to ask yet.
    file_state =
      subpattern_state(NodeRouter.get_node_snapshot(@graph_id, file_id), %SubpatternReference{
        standing_query_id: "exfiltration",
        subpattern_id: "file"
      })

    assert file_state.subscribed_to == MapSet.new()
    assert file_state.neighbors_by_answer == %{}

    # One incoming event node makes the file ask it about every EVENT child
    # requirement, because all three share the same direction and edge type.
    write_node(run_id, "incremental_state_write", properties: [{"type", "WRITE"}], labels: [])
    assert :ok = Testing.wait_for_quiescence(@graph_id)
    connect(run_id, "incremental_state_write", "incremental_state_file")
    assert :ok = Testing.wait_for_quiescence(@graph_id)

    file_state =
      subpattern_state(NodeRouter.get_node_snapshot(@graph_id, file_id), %SubpatternReference{
        standing_query_id: "exfiltration",
        subpattern_id: "file"
      })

    assert file_state.subscribed_to ==
             MapSet.new([
               %NodeSubpattern{subpattern_id: "write_event", node_id: write_id},
               %NodeSubpattern{subpattern_id: "read_event", node_id: write_id},
               %NodeSubpattern{subpattern_id: "delete_event", node_id: write_id}
             ])

    assert file_state.neighbors_by_answer == %{
             "write_event" => %{true => MapSet.new([write_id]), false => MapSet.new()},
             "read_event" => %{true => MapSet.new(), false => MapSet.new([write_id])},
             "delete_event" => %{true => MapSet.new(), false => MapSet.new([write_id])}
           }

    write_snapshot = NodeRouter.get_node_snapshot(@graph_id, write_id)

    write_state =
      subpattern_state(write_snapshot, %SubpatternReference{
        standing_query_id: "exfiltration",
        subpattern_id: "write_event"
      })

    assert write_state.subscribers == %{file_id => {:outgoing, @event_edge_type, file_id}}
    assert write_state.last_answers_sent == %{file_id => true}

    # The node participates in the root (every node tries the root) plus all
    # three EVENT child subpatterns the file asked about. Only the matching
    # write_event subpattern sends an answer; false answers stay silent.
    assert MapSet.new(Map.keys(write_snapshot.standing_query_states)) ==
             MapSet.new([
               %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "file"},
               %SubpatternReference{
                 standing_query_id: "exfiltration",
                 subpattern_id: "write_event"
               },
               %SubpatternReference{
                 standing_query_id: "exfiltration",
                 subpattern_id: "read_event"
               },
               %SubpatternReference{
                 standing_query_id: "exfiltration",
                 subpattern_id: "delete_event"
               }
             ])

    assert write_snapshot.standing_query_states[
             %SubpatternReference{standing_query_id: "exfiltration", subpattern_id: "read_event"}
           ].last_answers_sent ==
             %{}

    # A second candidate only adds its own subscriptions; it does not create a
    # spurious false answer or new subpattern state on the first node.
    write_node(run_id, "incremental_state_read", properties: [{"type", "READ"}], labels: [])
    assert :ok = Testing.wait_for_quiescence(@graph_id)
    connect(run_id, "incremental_state_read", "incremental_state_file")
    assert :ok = Testing.wait_for_quiescence(@graph_id)

    file_state =
      subpattern_state(NodeRouter.get_node_snapshot(@graph_id, file_id), %SubpatternReference{
        standing_query_id: "exfiltration",
        subpattern_id: "file"
      })

    assert file_state.subscribed_to ==
             MapSet.new([
               %NodeSubpattern{subpattern_id: "write_event", node_id: write_id},
               %NodeSubpattern{subpattern_id: "read_event", node_id: write_id},
               %NodeSubpattern{subpattern_id: "delete_event", node_id: write_id},
               %NodeSubpattern{subpattern_id: "write_event", node_id: read_id},
               %NodeSubpattern{subpattern_id: "read_event", node_id: read_id},
               %NodeSubpattern{subpattern_id: "delete_event", node_id: read_id}
             ])

    assert file_state.neighbors_by_answer == %{
             "write_event" => %{true => MapSet.new([write_id]), false => MapSet.new([read_id])},
             "read_event" => %{true => MapSet.new([read_id]), false => MapSet.new([write_id])},
             "delete_event" => %{
               true => MapSet.new(),
               false => MapSet.new([write_id, read_id])
             }
           }

    assert MapSet.member?(file_state.neighbors_by_answer["delete_event"].false, write_id)
  end

  defp subpattern_state(node_snapshot, subpattern_key) do
    Map.fetch!(node_snapshot.standing_query_states, subpattern_key)
  end

  defp write_exfiltration_fixture_graph(run_id) do
    planted_file_id = node_id(run_id, "planted_file")

    # Planted exfiltration chain.
    write_node(run_id, "planted_file",
      properties: [{"path", "/exfil/planted.txt"}],
      labels: ["File"]
    )

    write_node(run_id, "planted_write_event",
      properties: [{"type", "WRITE"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "planted_read_event",
      properties: [{"type", "READ"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "planted_delete_event",
      properties: [{"type", "DELETE"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "planted_process", properties: [{"pid", 4242}], labels: ["Process"])

    write_node(run_id, "planted_send_event",
      properties: [{"type", "SEND"}],
      labels: ["EndpointEvent"]
    )

    connect(run_id, "planted_write_event", "planted_file")
    connect(run_id, "planted_read_event", "planted_file")
    connect(run_id, "planted_delete_event", "planted_file")
    connect(run_id, "planted_process", "planted_delete_event")
    connect(run_id, "planted_process", "planted_send_event")

    # Benign look-alike 1: written and read, never deleted.
    write_node(run_id, "benign_file",
      properties: [{"path", "/data/benign.txt"}],
      labels: ["File"]
    )

    write_node(run_id, "benign_write_event",
      properties: [{"type", "WRITE"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "benign_read_event",
      properties: [{"type", "READ"}],
      labels: ["EndpointEvent"]
    )

    connect(run_id, "benign_write_event", "benign_file")
    connect(run_id, "benign_read_event", "benign_file")

    # Benign look-alike 2: deleted, but deleting process never sends.
    write_node(run_id, "no_send_file",
      properties: [{"path", "/data/no-send.txt"}],
      labels: ["File"]
    )

    write_node(run_id, "no_send_write_event",
      properties: [{"type", "WRITE"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "no_send_read_event",
      properties: [{"type", "READ"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "no_send_delete_event",
      properties: [{"type", "DELETE"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "no_send_process", properties: [{"pid", 11}], labels: ["Process"])
    connect(run_id, "no_send_write_event", "no_send_file")
    connect(run_id, "no_send_read_event", "no_send_file")
    connect(run_id, "no_send_delete_event", "no_send_file")
    connect(run_id, "no_send_process", "no_send_delete_event")

    # Benign look-alike 3: different process sends.
    write_node(run_id, "split_file", properties: [{"path", "/data/split.txt"}], labels: ["File"])

    write_node(run_id, "split_write_event",
      properties: [{"type", "WRITE"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "split_read_event",
      properties: [{"type", "READ"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "split_delete_event",
      properties: [{"type", "DELETE"}],
      labels: ["EndpointEvent"]
    )

    write_node(run_id, "split_deleter", properties: [{"pid", 12}], labels: ["Process"])
    write_node(run_id, "split_sender", properties: [{"pid", 13}], labels: ["Process"])

    write_node(run_id, "split_send_event",
      properties: [{"type", "SEND"}],
      labels: ["EndpointEvent"]
    )

    connect(run_id, "split_write_event", "split_file")
    connect(run_id, "split_read_event", "split_file")
    connect(run_id, "split_delete_event", "split_file")
    connect(run_id, "split_deleter", "split_delete_event")
    connect(run_id, "split_sender", "split_send_event")

    planted_file_id
  end

  defp write_node(run_id, name, opts) do
    properties = Keyword.get(opts, :properties, [])
    labels = Keyword.get(opts, :labels, [])
    property_ops = Enum.map(properties, fn {key, value} -> {:set_property, key, value} end)
    label_ops = Enum.map(labels, fn label -> {:add_label, label} end)

    :ok =
      NodeRouter.apply_write_operations(
        @graph_id,
        node_id(run_id, name),
        property_ops ++ label_ops
      )
  end

  defp connect(run_id, source_name, target_name) do
    :ok =
      NodeRouter.apply_edge(@graph_id, {
        node_id(run_id, source_name),
        @event_edge_type,
        node_id(run_id, target_name)
      })
  end

  defp node_id(run_id, name), do: NodeId.from_values(["incremental-delivery", run_id, name])
end
