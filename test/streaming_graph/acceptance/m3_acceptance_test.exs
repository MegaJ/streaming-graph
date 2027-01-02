defmodule StreamingGraph.M3AcceptanceTest do
  @moduledoc """
  M3 acceptance from docs/ARCHITECTURE.md section 15: the oracle finds the
  planted file in a hand-built graph.

  The graph mixes one planted write/read/delete/send chain with benign
  look-alikes. Each look-alike fails exactly one part of the exfiltration tree,
  so this test fails if the pattern or matcher silently drops a requirement.
  """

  use ExUnit.Case, async: true

  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.Testing.BatchMatcher

  @event_edge_type "EVENT"

  test "oracle finds exactly the planted file in a hand-built graph" do
    graph = hand_built_graph()

    assert MapSet.new(["planted_file"]) == BatchMatcher.match(graph, Patterns.exfiltration())
  end

  defp hand_built_graph do
    %{
      # The planted exfiltration sequence: the file is written, read, then
      # deleted by a process that sends the file out.
      "planted_file" =>
        graph_node(%{"path" => "/exfil/planted.txt"}, ["File"], [
          {:incoming, @event_edge_type, "planted_write_event"},
          {:incoming, @event_edge_type, "planted_read_event"},
          {:incoming, @event_edge_type, "planted_delete_event"}
        ]),
      "planted_write_event" =>
        graph_node(%{"type" => "WRITE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "planted_file"}
        ]),
      "planted_read_event" =>
        graph_node(%{"type" => "READ"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "planted_file"}
        ]),
      "planted_delete_event" =>
        graph_node(%{"type" => "DELETE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "planted_file"},
          {:incoming, @event_edge_type, "planted_process"}
        ]),
      "planted_process" =>
        graph_node(%{"pid" => 4242}, ["Process"], [
          {:outgoing, @event_edge_type, "planted_delete_event"},
          {:outgoing, @event_edge_type, "planted_send_event"}
        ]),
      "planted_send_event" =>
        graph_node(%{"type" => "SEND"}, ["EndpointEvent"], [
          {:incoming, @event_edge_type, "planted_process"}
        ]),
      # Benign: written and read, never deleted.
      "benign_file" =>
        graph_node(%{"path" => "/data/benign.txt"}, ["File"], [
          {:incoming, @event_edge_type, "benign_write_event"},
          {:incoming, @event_edge_type, "benign_read_event"}
        ]),
      "benign_write_event" =>
        graph_node(%{"type" => "WRITE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "benign_file"}
        ]),
      "benign_read_event" =>
        graph_node(%{"type" => "READ"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "benign_file"}
        ]),
      # Benign: written, read, then deleted, but the deleting process never sends.
      "no_send_file" =>
        graph_node(%{"path" => "/data/no-send.txt"}, ["File"], [
          {:incoming, @event_edge_type, "no_send_write_event"},
          {:incoming, @event_edge_type, "no_send_read_event"},
          {:incoming, @event_edge_type, "no_send_delete_event"}
        ]),
      "no_send_write_event" =>
        graph_node(%{"type" => "WRITE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "no_send_file"}
        ]),
      "no_send_read_event" =>
        graph_node(%{"type" => "READ"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "no_send_file"}
        ]),
      "no_send_delete_event" =>
        graph_node(%{"type" => "DELETE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "no_send_file"},
          {:incoming, @event_edge_type, "no_send_process"}
        ]),
      "no_send_process" =>
        graph_node(%{"pid" => 11}, ["Process"], [
          {:outgoing, @event_edge_type, "no_send_delete_event"}
        ]),
      # Benign: a send event exists, but a different process sends it.
      "split_process_file" =>
        graph_node(%{"path" => "/data/split-process.txt"}, ["File"], [
          {:incoming, @event_edge_type, "split_process_write_event"},
          {:incoming, @event_edge_type, "split_process_read_event"},
          {:incoming, @event_edge_type, "split_process_delete_event"}
        ]),
      "split_process_write_event" =>
        graph_node(%{"type" => "WRITE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "split_process_file"}
        ]),
      "split_process_read_event" =>
        graph_node(%{"type" => "READ"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "split_process_file"}
        ]),
      "split_process_delete_event" =>
        graph_node(%{"type" => "DELETE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "split_process_file"},
          {:incoming, @event_edge_type, "split_process_deleter"}
        ]),
      "split_process_deleter" =>
        graph_node(%{"pid" => 12}, ["Process"], [
          {:outgoing, @event_edge_type, "split_process_delete_event"}
        ]),
      "split_process_sender" =>
        graph_node(%{"pid" => 13}, ["Process"], [
          {:outgoing, @event_edge_type, "split_process_send_event"}
        ]),
      "split_process_send_event" =>
        graph_node(%{"type" => "SEND"}, ["EndpointEvent"], [
          {:incoming, @event_edge_type, "split_process_sender"}
        ]),
      # Benign: the deleting process sends a RECEIVE event, not a SEND event.
      "wrong_send_file" =>
        graph_node(%{"path" => "/data/wrong-send.txt"}, ["File"], [
          {:incoming, @event_edge_type, "wrong_send_write_event"},
          {:incoming, @event_edge_type, "wrong_send_read_event"},
          {:incoming, @event_edge_type, "wrong_send_delete_event"}
        ]),
      "wrong_send_write_event" =>
        graph_node(%{"type" => "WRITE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "wrong_send_file"}
        ]),
      "wrong_send_read_event" =>
        graph_node(%{"type" => "READ"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "wrong_send_file"}
        ]),
      "wrong_send_delete_event" =>
        graph_node(%{"type" => "DELETE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "wrong_send_file"},
          {:incoming, @event_edge_type, "wrong_send_process"}
        ]),
      "wrong_send_process" =>
        graph_node(%{"pid" => 14}, ["Process"], [
          {:outgoing, @event_edge_type, "wrong_send_delete_event"},
          {:outgoing, @event_edge_type, "wrong_send_send_event"}
        ]),
      "wrong_send_send_event" =>
        graph_node(%{"type" => "RECEIVE"}, ["EndpointEvent"], [
          {:incoming, @event_edge_type, "wrong_send_process"}
        ]),
      # Benign: written and read, then spawned, never deleted.
      "spawn_file" =>
        graph_node(%{"path" => "/data/spawn.txt"}, ["File"], [
          {:incoming, @event_edge_type, "spawn_write_event"},
          {:incoming, @event_edge_type, "spawn_read_event"},
          {:incoming, @event_edge_type, "spawn_event"}
        ]),
      "spawn_write_event" =>
        graph_node(%{"type" => "WRITE"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "spawn_file"}
        ]),
      "spawn_read_event" =>
        graph_node(%{"type" => "READ"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "spawn_file"}
        ]),
      "spawn_event" =>
        graph_node(%{"type" => "SPAWN"}, ["EndpointEvent"], [
          {:outgoing, @event_edge_type, "spawn_file"}
        ]),
      # Disconnected noise: a process with a send event but no file to exfiltrate.
      "orphan_process" =>
        graph_node(%{"pid" => 15}, ["Process"], [
          {:outgoing, @event_edge_type, "orphan_send_event"}
        ]),
      "orphan_send_event" =>
        graph_node(%{"type" => "SEND"}, ["EndpointEvent"], [
          {:incoming, @event_edge_type, "orphan_process"}
        ])
    }
  end

  defp graph_node(properties, labels, half_edges) do
    %{
      properties: properties,
      labels: MapSet.new(labels),
      half_edges: MapSet.new(half_edges)
    }
  end
end
