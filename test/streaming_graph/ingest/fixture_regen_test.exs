defmodule StreamingGraph.Ingest.FixtureRegenTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Ingest.NDJSONFile
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.FixtureRegen
  alias StreamingGraph.Testing.SyntheticAptRecords

  @default_graph_id StreamingGraph.default_graph_id()

  @moduletag :regenerate_fixtures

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

  test "regenerates committed APT fixtures when REGENERATE_FIXTURES is set" do
    if FixtureRegen.regenerate?("apt_detection") do
      endpoint_path = "test/fixtures/apt_detection/endpoint.ndjson"
      network_path = "test/fixtures/apt_detection/network.ndjson"

      fixture = SyntheticAptRecords.generate_fixture()

      SyntheticAptRecords.assert_endpoint_invariants!(
        fixture.endpoint,
        fixture.metadata.planted_file
      )

      endpoint =
        FixtureRegen.maybe_regenerate_ndjson!("apt_detection", endpoint_path, fn ->
          %{records: fixture.endpoint, metadata: Map.put(fixture.metadata, :kind, "endpoint")}
        end)

      network =
        FixtureRegen.maybe_regenerate_ndjson!("apt_detection", network_path, fn ->
          %{records: fixture.network, metadata: Map.put(fixture.metadata, :kind, "network")}
        end)

      assert endpoint.regenerated
      assert network.regenerated
      assert File.exists?(endpoint_path <> ".meta.json")

      Testing.clear_live_nodes()
      on_exit(fn -> Testing.clear_live_nodes() end)

      assert {:ok, %{malformed_lines: 0, failed: 0}} =
               StreamingGraph.ingest_records(
                 %NDJSONFile{path: endpoint_path},
                 @endpoint_ingest_query
               )

      assert :ok = Testing.wait_for_quiescence(@default_graph_id)

      planted = NodeId.from_values(["object", fixture.metadata.planted_file])

      assert NodeRouter.get_node_snapshot(planted).properties["data"] ==
               fixture.metadata.planted_file
    else
      IO.puts(
        "skipping fixture write (set REGENERATE_FIXTURES=1 or =apt_detection to regenerate)"
      )
    end
  end
end
