defmodule StreamingGraph.StandingQueryOutputAcceptanceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias StreamingGraph.Graphs
  alias StreamingGraph.Ingest.NDJSONFile
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph
  alias StreamingGraph.Testing.SyntheticAptRecords
  alias StreamingGraph.Testing.Tier0Queries

  @graph_id PrivateGraph.unique_id("standing-query-output-acceptance-test")
  @standing_query_name "exfiltration-detection"
  @planted_file "/tmp/miscellaneous.data"

  # The fixture builds the graph the way users do — records through the
  # ingest pipeline — so the acceptance test exercises ingest, the standing
  # query, and enrichment end to end.
  @ingest_query Tier0Queries.endpoint_ingest_query()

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
  WITH file, process, destination, writer,
       "http://localhost/#" + `text.urlencode`("id(file)='" + strId(file) + "'") AS url
  RETURN url, id(writer) AS writerId, id(destination) AS destinationId
  """

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "delivers one url row and creates the NEXT edges" do
    test_pid = self()
    node_ids = ingest_exfiltration_records()

    definition = %{
      name: @standing_query_name,
      query: @standing_query,
      mode: :distinct_id,
      enrichment_query: @enrichment_query,
      outputs: [
        %{
          name: "stolen-data",
          destination: {:callback, fn row -> send(test_pid, {:delivered, row}) end}
        }
      ]
    }

    assert {:ok, @standing_query_name} =
             StreamingGraph.register_standing_query(@graph_id, definition)

    assert :ok = Testing.wait_for_quiescence(@graph_id, 5_000)

    # wait_for_quiescence/1 is the barrier for delivery: by the time it
    # returns, the destination callback has already run.
    #
    # The writer and the destination node never appear in the standing
    # query's own match (`fileId` only) — asserting their ids here proves the
    # enrichment expands the match to nodes the standing query cannot see.
    assert_received {:delivered,
                     %{"url" => url, "writerId" => writer_id, "destinationId" => destination_id}}

    assert writer_id == node_ids.writer
    assert destination_id == node_ids.destination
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
    node_ids = ingest_exfiltration_records()

    definition = %{
      name: @standing_query_name,
      query: @standing_query,
      mode: :distinct_id,
      enrichment_query: @enrichment_query,
      outputs: [
        %{
          name: "raising-output",
          destination: {:callback, fn _row -> raise "destination boom" end}
        },
        %{
          name: "healthy-output",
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

    assert_received {:healthy,
                     %{"url" => url, "writerId" => writer_id, "destinationId" => destination_id}}

    assert writer_id == node_ids.writer
    assert destination_id == node_ids.destination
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
      ingest_exfiltration_records(%{write: 30, read: 20, delete: 40, send: 50})

    definition = %{
      name: @standing_query_name,
      query: @standing_query,
      mode: :distinct_id,
      enrichment_query: @enrichment_query,
      outputs: [
        %{
          name: "stolen-data",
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

  # Ingests the planted exfiltration sequence through the section 10.2
  # endpoint ingest query — the same pathway users build graphs with. Four
  # records are the exact subset that lets the standing query fire (the APT
  # recipe's planted sequence: one WRITE by one process, then READ, DELETE,
  # and SEND by the same other process). Node ids are deterministic because
  # `idFrom` hashes the record values.
  defp ingest_exfiltration_records(times \\ %{write: 10, read: 20, delete: 30, send: 40}) do
    records = %{
      write: %{
        "pid" => "excel",
        "event_type" => "WRITE",
        "object" => @planted_file,
        "time" => times.write,
        "sequence" => "s1"
      },
      read: %{
        "pid" => "ntclean",
        "event_type" => "READ",
        "object" => @planted_file,
        "time" => times.read,
        "sequence" => "s2"
      },
      delete: %{
        "pid" => "ntclean",
        "event_type" => "DELETE",
        "object" => @planted_file,
        "time" => times.delete,
        "sequence" => "s3"
      },
      send: %{
        "pid" => "ntclean",
        "event_type" => "SEND",
        "object" => "10.1.2.3:9000",
        "time" => times.send,
        "sequence" => "s4"
      }
    }

    path = Path.join(System.tmp_dir!(), "apt-recipe-#{System.unique_integer()}.ndjson")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, SyntheticAptRecords.to_ndjson!(Map.values(records)))

    assert {:ok, %{records: 4, applied: 4, malformed_lines: 0, failed: 0}} =
             StreamingGraph.ingest_records(@graph_id, %NDJSONFile{path: path}, @ingest_query)

    %{
      file: NodeId.from_values(["object", @planted_file]),
      write_event: NodeId.from_values(["endpoint_event", records.write]),
      read_event: NodeId.from_values(["endpoint_event", records.read]),
      delete_event: NodeId.from_values(["endpoint_event", records.delete]),
      send_event: NodeId.from_values(["endpoint_event", records.send]),
      writer: NodeId.from_values(["process", records.write["pid"]]),
      destination: NodeId.from_values(["object", records.send["object"]])
    }
  end

  defp next_neighbors(node_id, direction) do
    snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    for {^direction, "NEXT", neighbor_id} <- snapshot.half_edges,
        into: MapSet.new(),
        do: neighbor_id
  end
end
