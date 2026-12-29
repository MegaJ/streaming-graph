defmodule StreamingGraph.StandingQueryOutputAcceptanceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("standing-query-output-acceptance-test")
  @prefix "standing-query-output-acceptance-test"
  @standing_query_name "exfiltration-detection"

  @standing_query ~S"""
  MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
        (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
  WHERE write_event.type = "WRITE" AND read_event.type = "READ"
    AND delete_event.type = "DELETE" AND send_event.type = "SEND"
  RETURN DISTINCT id(file) AS fileId
  """

  @enrichment_query ~S"""
  MATCH (writer)-[:EVENT]->(write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event)<-[:EVENT]-(process),
        (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)-[:EVENT]->(destination)
  WHERE id(file) = $that.fileId
    AND write_event.type = "WRITE" AND read_event.type = "READ"
    AND delete_event.type = "DELETE" AND send_event.type = "SEND"
    AND write_event.time < read_event.time
    AND read_event.time < delete_event.time
    AND read_event.time < send_event.time
  CREATE (write_event)-[:NEXT]->(read_event)-[:NEXT]->(send_event)-[:NEXT]->(delete_event)
  WITH file, process, destination,
       "http://localhost/#" + `text.urlencode`("id(file)='" + strId(file) + "'") AS url
  RETURN url
  """

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "delivers one url row and creates the NEXT edges" do
    test_pid = self()
    node_ids = build_exfiltration_graph(@graph_id)

    definition = %{
      name: @standing_query_name,
      query: @standing_query,
      mode: :distinct_id,
      outputs: [
        %{
          name: "stolen-data",
          enrichment_query: @enrichment_query,
          destination: {:callback, fn row -> send(test_pid, {:delivered, row}) end}
        }
      ]
    }

    assert {:ok, @standing_query_name} =
             StreamingGraph.register_standing_query(@graph_id, definition)

    assert :ok = Testing.wait_for_quiescence(@graph_id, 5_000)

    # wait_for_quiescence/1 is the barrier for delivery: by the time it
    # returns, the destination callback has already run.
    assert_received {:delivered, %{"url" => url}}
    assert String.starts_with?(url, "http://localhost/#")
    refute_received {:delivered, _other_row}

    assert Manager.matches(@graph_id, @standing_query_name) == [
             %{"fileId" => node_ids.file}
           ]

    assert next_neighbors(node_ids.write_event, :outgoing) == MapSet.new([node_ids.read_event])
    assert next_neighbors(node_ids.read_event, :outgoing) == MapSet.new([node_ids.send_event])
    assert next_neighbors(node_ids.send_event, :outgoing) == MapSet.new([node_ids.delete_event])
  end

  test "a raising destination callback neither crashes the manager nor stops other outputs" do
    test_pid = self()
    node_ids = build_exfiltration_graph(@graph_id)

    definition = %{
      name: @standing_query_name,
      query: @standing_query,
      mode: :distinct_id,
      outputs: [
        %{
          name: "raising-output",
          destination: {:callback, fn _row -> raise "destination boom" end}
        },
        %{
          name: "healthy-output",
          enrichment_query: @enrichment_query,
          destination: {:callback, fn row -> send(test_pid, {:healthy, row}) end}
        }
      ]
    }

    log =
      capture_log(fn ->
        assert {:ok, @standing_query_name} =
                 StreamingGraph.register_standing_query(@graph_id, definition)

        assert :ok = Testing.wait_for_quiescence(@graph_id, 5_000)

        manager_pid = Graphs.fetch_context(@graph_id).standing_query_manager
        assert Process.alive?(manager_pid)
      end)

    assert_received {:healthy, %{"url" => url}}
    assert String.starts_with?(url, "http://localhost/#")
    assert log =~ "raising-output"
    assert log =~ "destination boom"

    assert Manager.matches(@graph_id, @standing_query_name) == [
             %{"fileId" => node_ids.file}
           ]
  end

  test "a planted sequence with inverted event times matches but delivers no enrichment rows" do
    test_pid = self()

    node_ids =
      build_exfiltration_graph(@graph_id, %{write: 30, read: 20, delete: 40, send: 50})

    definition = %{
      name: @standing_query_name,
      query: @standing_query,
      mode: :distinct_id,
      outputs: [
        %{
          name: "stolen-data",
          enrichment_query: @enrichment_query,
          destination: {:callback, fn row -> send(test_pid, {:delivered, row}) end}
        }
      ]
    }

    assert {:ok, @standing_query_name} =
             StreamingGraph.register_standing_query(@graph_id, definition)

    assert :ok = Testing.wait_for_quiescence(@graph_id, 5_000)

    assert Manager.matches(@graph_id, @standing_query_name) == [
             %{"fileId" => node_ids.file}
           ]

    refute_received {:delivered, _row}
  end

  # Builds the exfiltration fixture through the public one-shot write path so
  # the test exercises the same graph shape ingest produces.
  defp build_exfiltration_graph(graph_id, times \\ %{write: 10, read: 20, delete: 30, send: 40}) do
    node_ids = %{
      writer: NodeId.from_values([@prefix, "writer"]),
      write_event: NodeId.from_values([@prefix, "write_event"]),
      file: NodeId.from_values([@prefix, "file"]),
      read_event: NodeId.from_values([@prefix, "read_event"]),
      process: NodeId.from_values([@prefix, "process"]),
      delete_event: NodeId.from_values([@prefix, "delete_event"]),
      send_event: NodeId.from_values([@prefix, "send_event"]),
      destination: NodeId.from_values([@prefix, "destination"])
    }

    write_event_properties(graph_id, {node_ids.write_event, "WRITE", times.write})
    write_event_properties(graph_id, {node_ids.read_event, "READ", times.read})
    write_event_properties(graph_id, {node_ids.delete_event, "DELETE", times.delete})
    write_event_properties(graph_id, {node_ids.send_event, "SEND", times.send})

    for {source, target} <- [
          {:writer, :write_event},
          {:write_event, :file},
          {:read_event, :file},
          {:process, :read_event},
          {:delete_event, :file},
          {:process, :delete_event},
          {:process, :send_event},
          {:send_event, :destination}
        ] do
      create_event_edge(graph_id, Map.fetch!(node_ids, source), Map.fetch!(node_ids, target))
    end

    node_ids
  end

  defp write_event_properties(graph_id, {node_id, type, time}) do
    assert {:ok, []} =
             StreamingGraph.run_query(
               graph_id,
               "MATCH (n) WHERE id(n) = $id SET n.type = $type, n.time = $time",
               %{"id" => node_id, "type" => type, "time" => time}
             )
  end

  defp create_event_edge(graph_id, source_id, target_id) do
    assert {:ok, []} =
             StreamingGraph.run_query(
               graph_id,
               "MATCH (source), (target) " <>
                 "WHERE id(source) = $sourceId AND id(target) = $targetId " <>
                 "CREATE (source)-[:EVENT]->(target)",
               %{"sourceId" => source_id, "targetId" => target_id}
             )
  end

  defp next_neighbors(node_id, direction) do
    snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    for {^direction, "NEXT", neighbor_id} <- snapshot.half_edges,
        into: MapSet.new(),
        do: neighbor_id
  end
end
