# M6.9 acceptance: NDJSON file ingest (docs/ARCHITECTURE.md section 11.1).
# Every record reuses the one-shot plan lowered once per invocation, and
# idempotent writes make shuffled and duplicated lines converge to one graph.
defmodule StreamingGraph.IngestTest.CountingNormalizer do
  @moduledoc false

  @behaviour StreamingGraph.Cypher.Normalizer.OneShot

  @impl StreamingGraph.Cypher.Normalizer.OneShot
  def normalize_one_shot_query(parsed, options) do
    send(self(), :one_shot_lowered)
    StreamingGraph.Cypher.Normalizer.Decypher.OneShot.normalize_one_shot_query(parsed, options)
  end
end

defmodule StreamingGraph.IngestTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Ingest.NDJSONFile
  alias StreamingGraph.IngestTest.CountingNormalizer
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph
  alias StreamingGraph.Testing.SyntheticAptRecords

  @graph_id PrivateGraph.unique_id("ingest-test")

  @endpoint_fixture "test/fixtures/apt_detection/endpoint.ndjson"

  @moduletag :tmp_dir

  @endpoint_ingest_query ~S"""
  MATCH (process), (event), (object)
  WHERE id(process) = idFrom("process", $that.pid)
    AND id(event) = idFrom("endpoint_event", $that)
    AND id(object) = idFrom("object", $that.object)
  SET process:Process, process.pid = $that.pid,
      event:EndpointEvent, event.type = $that.event_type, event.time = $that.time,
      object.data = $that.object
  CREATE (process)-[:EVENT]->(event)-[:EVENT]->(object)
  """

  @network_ingest_query ~S"""
  MATCH (source), (destination), (event)
  WHERE id(source) = idFrom("endpoint", $that.src_ip + ":" + $that.src_port)
    AND id(destination) = idFrom("endpoint", $that.dst_ip + ":" + $that.dst_port)
    AND id(event) = idFrom("network_event", $that)
  SET source.address = $that.src_ip + ":" + $that.src_port, source:Endpoint,
      destination.address = $that.dst_ip + ":" + $that.dst_port, destination:Endpoint,
      event.proto = $that.proto, event.time = $that.time, event.detail = $that.detail,
      event:NetworkTraffic
  CREATE (source)-[:NET_TRAFFIC]->(event)-[:NET_TRAFFIC]->(destination)
  """

  @custom_parameter_query ~S"""
  MATCH (node)
  WHERE id(node) = idFrom("custom", $record.key)
  SET node.value = $record.key
  """

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  describe "order and duplicate independence" do
    test "shuffled and duplicated endpoint records converge to the ordered graph", %{
      tmp_dir: tmp_dir
    } do
      records = SyntheticAptRecords.generate_endpoint(seed: 101, noise_count: 12).records

      assert_convergence(
        tmp_dir,
        {"endpoint", @endpoint_ingest_query, records, &endpoint_node_ids/1}
      )
    end

    test "shuffled and duplicated network records converge to the ordered graph", %{
      tmp_dir: tmp_dir
    } do
      records = SyntheticAptRecords.generate_network(seed: 202, count: 10).records

      assert_convergence(
        tmp_dir,
        {"network", @network_ingest_query, records, &network_node_ids/1}
      )
    end
  end

  describe "summary and options" do
    test "counts blank lines, malformed JSON, and failing records without aborting", %{
      tmp_dir: tmp_dir
    } do
      valid = %{"pid" => "p-1", "event_type" => "WRITE", "time" => 1, "object" => "/tmp/a.txt"}
      missing_field = %{"pid" => "p-9", "event_type" => "WRITE"}

      lines = [
        "",
        "   ",
        Jason.encode!(valid),
        "{not json",
        # A missing field inside a decoded object evaluates to null and still
        # ingests; a record without the $that object itself fails the plan.
        Jason.encode!(missing_field),
        "42",
        Jason.encode!(valid)
      ]

      path = write_ndjson!(Path.join(tmp_dir, "mixed.ndjson"), lines)

      assert {:ok, %{records: 4, applied: 3, malformed_lines: 1, failed: 1}} =
               StreamingGraph.ingest_records(
                 @graph_id,
                 %NDJSONFile{path: path},
                 @endpoint_ingest_query
               )

      assert :ok = Testing.wait_for_quiescence(@graph_id)

      assert NodeRouter.get_node_snapshot(
               @graph_id,
               NodeId.from_values(["endpoint_event", valid])
             ).properties == %{"type" => "WRITE", "time" => 1}

      assert NodeRouter.get_node_snapshot(
               @graph_id,
               NodeId.from_values(["endpoint_event", missing_field])
             ).labels == MapSet.new(["EndpointEvent"])
    end

    test "lowers the query once per invocation", %{tmp_dir: tmp_dir} do
      lines =
        [
          %{"pid" => "p-1", "event_type" => "WRITE", "time" => 1, "object" => "/tmp/a.txt"},
          %{"pid" => "p-2", "event_type" => "READ", "time" => 2, "object" => "/tmp/a.txt"}
        ]
        |> Enum.map(&Jason.encode!/1)

      path = write_ndjson!(Path.join(tmp_dir, "two.ndjson"), lines)

      assert {:ok, %{records: 2, applied: 2, malformed_lines: 0, failed: 0}} =
               StreamingGraph.ingest_records(
                 @graph_id,
                 %NDJSONFile{path: path},
                 @endpoint_ingest_query,
                 one_shot_normalizer: CountingNormalizer
               )

      assert_received :one_shot_lowered
      refute_received :one_shot_lowered
    end

    test "accepts a custom parameter name and max concurrency", %{tmp_dir: tmp_dir} do
      lines = [%{"key" => "alpha"}, %{"key" => "beta"}] |> Enum.map(&Jason.encode!/1)
      path = write_ndjson!(Path.join(tmp_dir, "custom.ndjson"), lines)

      assert {:ok, %{records: 2, applied: 2, malformed_lines: 0, failed: 0}} =
               StreamingGraph.ingest_records(
                 @graph_id,
                 %NDJSONFile{path: path},
                 @custom_parameter_query,
                 parameter_name: "record",
                 max_concurrency: 1
               )

      assert :ok = Testing.wait_for_quiescence(@graph_id)

      for key <- ["alpha", "beta"] do
        assert NodeRouter.get_node_snapshot(
                 @graph_id,
                 NodeId.from_values(["custom", key])
               ).properties == %{"value" => key}
      end
    end

    test "returns the lowering error when the ingest query is invalid", %{tmp_dir: tmp_dir} do
      path = write_ndjson!(Path.join(tmp_dir, "empty.ndjson"), [])

      assert {:error, %Error{kind: :syntax}} =
               StreamingGraph.ingest_records(
                 @graph_id,
                 %NDJSONFile{path: path},
                 "NOT A CYPHER QUERY"
               )
    end
  end

  describe "committed synthetic fixture" do
    test "ingests the committed endpoint fixture and materializes the planted file" do
      lines = @endpoint_fixture |> File.read!() |> String.split("\n", trim: true)
      records = Enum.map(lines, &Jason.decode!/1)
      planted_file = planted_file_from_fixture!(records)

      assert {:ok, %{records: count, applied: count, malformed_lines: 0, failed: 0}} =
               StreamingGraph.ingest_records(
                 @graph_id,
                 %NDJSONFile{path: @endpoint_fixture},
                 @endpoint_ingest_query
               )

      assert count == length(lines)
      assert :ok = Testing.wait_for_quiescence(@graph_id)

      planted = NodeId.from_values(["object", planted_file])

      assert NodeRouter.get_node_snapshot(@graph_id, planted).properties["data"] == planted_file
    end
  end

  # Convergence is only expected for monotone writes. The endpoint query sets
  # each process/object property to the same value derived from the node's id
  # key, sets event properties only from the unique record that defines the
  # event, and only adds edges, so any order or duplication is equivalent to
  # unioning the keys. A non-monotonic write (for example toggling a boolean)
  # would legitimately make order matter and is intentionally not generated.
  property "generated endpoint records converge regardless of order and duplicates", %{
    tmp_dir: tmp_dir
  } do
    check all(
            records <- list_of(endpoint_record_generator(), min_length: 1, max_length: 8),
            max_runs: 15
          ) do
      lines = Enum.map(records, &Jason.encode!/1)
      node_ids = endpoint_node_ids(records)
      shuffled = (lines ++ Enum.take(lines, min(2, length(lines)))) |> Enum.shuffle()

      ordered =
        ingest_and_snapshot(
          new_graph!("ingest-prop-ordered"),
          Path.join(tmp_dir, "p-ordered.ndjson"),
          {@endpoint_ingest_query, lines, node_ids}
        )

      shuffled_snap =
        ingest_and_snapshot(
          new_graph!("ingest-prop-shuffled"),
          Path.join(tmp_dir, "p-shuffled.ndjson"),
          {@endpoint_ingest_query, shuffled, node_ids}
        )

      assert shuffled_snap == ordered
    end
  end

  defp assert_convergence(tmp_dir, {name, query, records, node_ids_fun}) do
    lines = Enum.map(records, &Jason.encode!/1)
    node_ids = node_ids_fun.(records)
    shuffled_lines = (lines ++ Enum.take(lines, 2)) |> Enum.shuffle()

    ordered =
      ingest_and_snapshot(
        new_graph!("#{name}-ordered"),
        Path.join(tmp_dir, "#{name}-ordered.ndjson"),
        {query, lines, node_ids}
      )

    shuffled =
      ingest_and_snapshot(
        new_graph!("#{name}-shuffled"),
        Path.join(tmp_dir, "#{name}-shuffled.ndjson"),
        {query, shuffled_lines, node_ids}
      )

    assert shuffled == ordered
  end

  defp ingest_and_snapshot(graph_id, path, {query, lines, node_ids}) do
    write_ndjson!(path, lines)
    count = length(lines)

    assert {:ok, %{records: ^count, applied: ^count, malformed_lines: 0, failed: 0}} =
             StreamingGraph.ingest_records(graph_id, %NDJSONFile{path: path}, query)

    :ok = Testing.wait_for_quiescence(graph_id)
    Map.new(node_ids, &{&1, NodeRouter.get_node_snapshot(graph_id, &1)})
  end

  defp new_graph!(prefix) do
    graph_id = PrivateGraph.unique_id(prefix)
    :ok = PrivateGraph.start!(graph_id)
    graph_id
  end

  defp write_ndjson!(path, lines) do
    content = Enum.map_join(lines, "\n", &if(is_binary(&1), do: &1, else: Jason.encode!(&1)))
    File.write!(path, if(content == "", do: "", else: content <> "\n"))
    path
  end

  defp endpoint_node_ids(records) do
    Enum.uniq(
      for record <- records,
          id <- [
            NodeId.from_values(["process", record["pid"]]),
            NodeId.from_values(["endpoint_event", record]),
            NodeId.from_values(["object", record["object"]])
          ],
          do: id
    )
  end

  defp network_node_ids(records) do
    Enum.uniq(
      for record <- records,
          endpoint = record["src_ip"] <> ":" <> to_string(record["src_port"]),
          dest = record["dst_ip"] <> ":" <> to_string(record["dst_port"]),
          id <- [
            NodeId.from_values(["endpoint", endpoint]),
            NodeId.from_values(["network_event", record]),
            NodeId.from_values(["endpoint", dest])
          ],
          do: id
    )
  end

  defp endpoint_record_generator do
    gen all(
          pid <- one_of([integer(1..50_000), string(:alphanumeric, min_length: 1, max_length: 8)]),
          event_type <- member_of(~w(WRITE READ DELETE SEND RECEIVE SPAWN OPEN)),
          time <- integer(1_638_338_400_000..1_638_400_000_000),
          object <- endpoint_object_generator(),
          seq <- integer(1..100_000)
        ) do
      %{
        "pid" => pid,
        "event_type" => event_type,
        "time" => time,
        "object" => object,
        "sequence" => Integer.to_string(seq)
      }
    end
  end

  defp endpoint_object_generator do
    one_of([
      map(string(:alphanumeric, min_length: 1, max_length: 12), &"/tmp/#{&1}.data"),
      map(integer(1..65_535), &"10.1.2.3:#{&1}"),
      integer(1..20_000)
    ])
  end

  # The committed fixture keeps the planted file stable, but the generator can
  # vary it on regeneration; recover it from the planted exfil shape.
  defp planted_file_from_fixture!(records) do
    write_objects =
      for %{"event_type" => "WRITE", "object" => object} <- records, is_binary(object), do: object

    planted =
      Enum.find(write_objects, fn object ->
        Enum.any?(records, &(&1["event_type"] == "READ" and &1["object"] == object)) and
          Enum.any?(records, &(&1["event_type"] == "DELETE" and &1["object"] == object))
      end)

    planted || flunk("committed endpoint fixture missing a planted exfil file object")
  end
end
