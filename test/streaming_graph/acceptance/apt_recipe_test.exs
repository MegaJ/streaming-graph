defmodule StreamingGraph.StandingQueryDetectionAcceptanceTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Ingest.NDJSONFile
  alias StreamingGraph.NodeId
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph
  alias StreamingGraph.Testing.SyntheticAptRecords
  alias StreamingGraph.Testing.Tier0Queries

  # TODO(sg-zhn.10, pipeline PRs): with pipeline support this test grows the
  # enrichment and egress legs — the enrichment query creates the NEXT edges
  # and returns url/writerId/destinationId rows delivered to a destination,
  # completing the section 2.3 MVP acceptance. Detection-only until then.

  @graph_id PrivateGraph.unique_id("standing-query-detection-acceptance-test")
  @standing_query_name "exfiltration-detection"
  @planted_file "/tmp/miscellaneous.data"

  # The fixture builds the graph the way users do — records through the
  # ingest pipeline — so the acceptance test exercises ingest and the
  # standing query end to end.
  @ingest_query Tier0Queries.endpoint_ingest_query()

  @standing_query ~S"""
  MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
        (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
  WHERE write_event.type = "WRITE" AND read_event.type = "READ"
    AND delete_event.type = "DELETE" AND send_event.type = "SEND"
  RETURN DISTINCT id(file) AS fileId
  """

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "records exactly one match for the file node" do
    node_ids = ingest_exfiltration_records()

    definition = %{
      name: @standing_query_name,
      query: @standing_query,
      mode: :distinct_id
    }

    assert {:ok, @standing_query_name} =
             StreamingGraph.register_standing_query(@graph_id, definition)

    assert :ok = Testing.wait_for_quiescence(@graph_id, 5_000)

    # Detection only: the standing query records the match, and nothing is
    # delivered anywhere. Enrichment and destinations arrive with pipelines
    # (docs/domains/egress.md, issue #189).
    assert StreamingGraph.matches(@graph_id, @standing_query_name) == [
             %{"fileId" => node_ids.file}
           ]
  end

  test "a planted sequence with inverted event times still matches" do
    node_ids =
      ingest_exfiltration_records(%{write: 30, read: 20, delete: 40, send: 50})

    definition = %{
      name: @standing_query_name,
      query: @standing_query,
      mode: :distinct_id
    }

    assert {:ok, @standing_query_name} =
             StreamingGraph.register_standing_query(@graph_id, definition)

    assert :ok = Testing.wait_for_quiescence(@graph_id, 5_000)

    # The standing query's pattern does not constrain event times, so the
    # inverted sequence still satisfies it. Filtering by time is the
    # enrichment's job — a pipeline concern, not a detection concern.
    assert StreamingGraph.matches(@graph_id, @standing_query_name) == [
             %{"fileId" => node_ids.file}
           ]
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
      send_event: NodeId.from_values(["endpoint_event", records.send])
    }
  end
end
