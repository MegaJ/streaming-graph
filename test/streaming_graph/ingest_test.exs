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
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.IngestTest.CountingNormalizer
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing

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

  @endpoint_records [
    %{"pid" => "p-1", "event_type" => "WRITE", "time" => 1, "object" => "/tmp/a.txt"},
    %{"pid" => "p-2", "event_type" => "READ", "time" => 2, "object" => "/tmp/a.txt"},
    %{"pid" => "p-3", "event_type" => "CONNECT", "time" => 3, "object" => "10.0.0.1:443"}
  ]

  @network_records [
    %{
      "src_ip" => "10.0.0.1",
      "src_port" => "80",
      "dst_ip" => "10.0.0.2",
      "dst_port" => "443",
      "proto" => "tcp",
      "time" => 7,
      "detail" => "syn"
    },
    %{
      "src_ip" => "10.0.0.2",
      "src_port" => "443",
      "dst_ip" => "10.0.0.3",
      "dst_port" => "8080",
      "proto" => "udp",
      "time" => 9,
      "detail" => "ack"
    }
  ]

  setup do
    Testing.clear_live_nodes()
    on_exit(fn -> Testing.clear_live_nodes() end)
    :ok
  end

  describe "order and duplicate independence" do
    test "shuffled and duplicated endpoint records converge to the ordered graph", %{
      tmp_dir: tmp_dir
    } do
      ordered_lines = Enum.map(@endpoint_records, &Jason.encode!/1)
      :rand.seed(:exsss, {1, 2, 3})
      shuffled_lines = (ordered_lines ++ Enum.take(ordered_lines, 2)) |> Enum.shuffle()

      ordered =
        ingest_and_snapshot(
          Path.join(tmp_dir, "ordered.ndjson"),
          {@endpoint_ingest_query, ordered_lines, endpoint_node_ids()}
        )

      Testing.clear_live_nodes()

      shuffled =
        ingest_and_snapshot(
          Path.join(tmp_dir, "shuffled.ndjson"),
          {@endpoint_ingest_query, shuffled_lines, endpoint_node_ids()}
        )

      assert shuffled == ordered
    end

    test "shuffled and duplicated network records converge to the ordered graph", %{
      tmp_dir: tmp_dir
    } do
      ordered_lines = Enum.map(@network_records, &Jason.encode!/1)
      :rand.seed(:exsss, {4, 5, 6})
      shuffled_lines = (ordered_lines ++ Enum.take(ordered_lines, 2)) |> Enum.shuffle()

      ordered =
        ingest_and_snapshot(
          Path.join(tmp_dir, "ordered.ndjson"),
          {@network_ingest_query, ordered_lines, network_node_ids()}
        )

      Testing.clear_live_nodes()

      shuffled =
        ingest_and_snapshot(
          Path.join(tmp_dir, "shuffled.ndjson"),
          {@network_ingest_query, shuffled_lines, network_node_ids()}
        )

      assert shuffled == ordered
    end
  end

  describe "summary and options" do
    test "counts blank lines, malformed JSON, and failing records without aborting", %{
      tmp_dir: tmp_dir
    } do
      valid = hd(@endpoint_records)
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
               StreamingGraph.ingest_ndjson_file(path, @endpoint_ingest_query)

      assert :ok = Testing.wait_for_quiescence()

      event_id = NodeId.from_values(["endpoint_event", valid])

      assert NodeRouter.get_node_snapshot(event_id).properties == %{
               "type" => "WRITE",
               "time" => 1
             }

      assert NodeRouter.get_node_snapshot(NodeId.from_values(["endpoint_event", missing_field])).labels ==
               MapSet.new(["EndpointEvent"])
    end

    test "lowers the query once per invocation", %{tmp_dir: tmp_dir} do
      lines = @endpoint_records |> Enum.take(2) |> Enum.map(&Jason.encode!/1)
      path = write_ndjson!(Path.join(tmp_dir, "two.ndjson"), lines)

      assert {:ok, %{records: 2, applied: 2, malformed_lines: 0, failed: 0}} =
               StreamingGraph.ingest_ndjson_file(path, @endpoint_ingest_query,
                 one_shot_normalizer: CountingNormalizer
               )

      assert_received :one_shot_lowered
      refute_received :one_shot_lowered
    end

    test "accepts a custom parameter name and max concurrency", %{tmp_dir: tmp_dir} do
      lines =
        [%{"key" => "alpha"}, %{"key" => "beta"}]
        |> Enum.map(&Jason.encode!/1)

      path = write_ndjson!(Path.join(tmp_dir, "custom.ndjson"), lines)

      assert {:ok, %{records: 2, applied: 2, malformed_lines: 0, failed: 0}} =
               StreamingGraph.ingest_ndjson_file(path, @custom_parameter_query,
                 parameter_name: "record",
                 max_concurrency: 1
               )

      assert :ok = Testing.wait_for_quiescence()

      assert NodeRouter.get_node_snapshot(NodeId.from_values(["custom", "alpha"])).properties ==
               %{
                 "value" => "alpha"
               }

      assert NodeRouter.get_node_snapshot(NodeId.from_values(["custom", "beta"])).properties == %{
               "value" => "beta"
             }
    end

    test "returns the lowering error when the ingest query is invalid", %{tmp_dir: tmp_dir} do
      path = write_ndjson!(Path.join(tmp_dir, "empty.ndjson"), [])

      assert {:error, %Error{kind: :syntax}} =
               StreamingGraph.ingest_ndjson_file(path, "NOT A CYPHER QUERY")
    end
  end

  defp ingest_and_snapshot(path, {query, lines, node_ids}) do
    write_ndjson!(path, lines)
    count = length(lines)

    assert {:ok, %{records: ^count, applied: ^count, malformed_lines: 0, failed: 0}} =
             StreamingGraph.ingest_ndjson_file(path, query)

    :ok = Testing.wait_for_quiescence()
    Map.new(node_ids, &{&1, NodeRouter.get_node_snapshot(&1)})
  end

  defp write_ndjson!(path, lines) do
    content =
      lines
      |> Enum.map_join("\n", fn line ->
        if is_binary(line), do: line, else: Jason.encode!(line)
      end)

    File.write!(path, if(content == "", do: "", else: content <> "\n"))
    path
  end

  defp endpoint_node_ids do
    for record <- @endpoint_records,
        node_id <- [
          NodeId.from_values(["process", record["pid"]]),
          NodeId.from_values(["endpoint_event", record]),
          NodeId.from_values(["object", record["object"]])
        ] do
      node_id
    end
    |> Enum.uniq()
  end

  defp network_node_ids do
    for record <- @network_records,
        node_id <- [
          NodeId.from_values(["endpoint", record["src_ip"] <> ":" <> record["src_port"]]),
          NodeId.from_values(["network_event", record]),
          NodeId.from_values(["endpoint", record["dst_ip"] <> ":" <> record["dst_port"]])
        ] do
      node_id
    end
    |> Enum.uniq()
  end
end
