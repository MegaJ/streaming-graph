# The write-path done-when: one record of each tier-0 ingest query, run
# through the public run_query/4 boundary, builds the documented graph, and
# running the same record again changes nothing (at-least-once ingestion
# converges because every write is an idempotent set-add).
defmodule StreamingGraph.OneShot.WriteAcceptanceTest do
  use ExUnit.Case, async: true

  alias StreamingGraph
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("write-acceptance-test")

  # The two tier-0 ingest queries, verbatim.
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

  @endpoint_record %{
    "pid" => "p-1",
    "event_type" => "CONNECT",
    "time" => 5,
    "object" => "data-payload"
  }

  @network_record %{
    "src_ip" => "10.0.0.1",
    "src_port" => "80",
    "dst_ip" => "10.0.0.2",
    "dst_port" => "443",
    "proto" => "tcp",
    "time" => 7,
    "detail" => "syn"
  }

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  describe "the endpoint ingest query" do
    test "one record builds the documented process -> event -> object graph" do
      assert {:ok, []} =
               StreamingGraph.run_query(@graph_id, @endpoint_ingest_query, %{
                 "that" => @endpoint_record
               })

      assert :ok = Testing.wait_for_quiescence(@graph_id)

      process_id = NodeId.from_values(["process", "p-1"])
      event_id = NodeId.from_values(["endpoint_event", @endpoint_record])
      object_id = NodeId.from_values(["object", "data-payload"])

      process = NodeRouter.get_node_snapshot(@graph_id, process_id)
      assert MapSet.to_list(process.labels) == ["Process"]
      assert process.properties == %{"pid" => "p-1"}
      assert MapSet.to_list(process.half_edges) == [{:outgoing, "EVENT", event_id}]

      event = NodeRouter.get_node_snapshot(@graph_id, event_id)
      assert MapSet.to_list(event.labels) == ["EndpointEvent"]
      assert event.properties == %{"type" => "CONNECT", "time" => 5}

      assert event.half_edges ==
               MapSet.new([{:incoming, "EVENT", process_id}, {:outgoing, "EVENT", object_id}])

      object = NodeRouter.get_node_snapshot(@graph_id, object_id)
      assert MapSet.to_list(object.labels) == []
      assert object.properties == %{"data" => "data-payload"}
      assert MapSet.to_list(object.half_edges) == [{:incoming, "EVENT", event_id}]
    end

    test "running the same record again changes nothing" do
      assert {:ok, []} =
               StreamingGraph.run_query(@graph_id, @endpoint_ingest_query, %{
                 "that" => @endpoint_record
               })

      node_ids = [
        NodeId.from_values(["process", "p-1"]),
        NodeId.from_values(["endpoint_event", @endpoint_record]),
        NodeId.from_values(["object", "data-payload"])
      ]

      before = Enum.map(node_ids, &NodeRouter.get_node_snapshot(@graph_id, &1))

      assert {:ok, []} =
               StreamingGraph.run_query(@graph_id, @endpoint_ingest_query, %{
                 "that" => @endpoint_record
               })

      assert :ok = Testing.wait_for_quiescence(@graph_id)
      assert Enum.map(node_ids, &NodeRouter.get_node_snapshot(@graph_id, &1)) == before
    end
  end

  describe "the network ingest query" do
    test "one record builds the documented source -> event -> destination graph" do
      assert {:ok, []} =
               StreamingGraph.run_query(@graph_id, @network_ingest_query, %{
                 "that" => @network_record
               })

      assert :ok = Testing.wait_for_quiescence(@graph_id)

      source_id = NodeId.from_values(["endpoint", "10.0.0.1:80"])
      destination_id = NodeId.from_values(["endpoint", "10.0.0.2:443"])
      event_id = NodeId.from_values(["network_event", @network_record])

      source = NodeRouter.get_node_snapshot(@graph_id, source_id)
      assert MapSet.to_list(source.labels) == ["Endpoint"]
      assert source.properties == %{"address" => "10.0.0.1:80"}
      assert MapSet.to_list(source.half_edges) == [{:outgoing, "NET_TRAFFIC", event_id}]

      event = NodeRouter.get_node_snapshot(@graph_id, event_id)
      assert MapSet.to_list(event.labels) == ["NetworkTraffic"]
      assert event.properties == %{"proto" => "tcp", "time" => 7, "detail" => "syn"}

      assert event.half_edges ==
               MapSet.new([
                 {:incoming, "NET_TRAFFIC", source_id},
                 {:outgoing, "NET_TRAFFIC", destination_id}
               ])

      destination = NodeRouter.get_node_snapshot(@graph_id, destination_id)
      assert MapSet.to_list(destination.labels) == ["Endpoint"]
      assert destination.properties == %{"address" => "10.0.0.2:443"}
      assert MapSet.to_list(destination.half_edges) == [{:incoming, "NET_TRAFFIC", event_id}]
    end

    test "running the same record again changes nothing" do
      assert {:ok, []} =
               StreamingGraph.run_query(@graph_id, @network_ingest_query, %{
                 "that" => @network_record
               })

      node_ids = [
        NodeId.from_values(["endpoint", "10.0.0.1:80"]),
        NodeId.from_values(["endpoint", "10.0.0.2:443"]),
        NodeId.from_values(["network_event", @network_record])
      ]

      before = Enum.map(node_ids, &NodeRouter.get_node_snapshot(@graph_id, &1))

      assert {:ok, []} =
               StreamingGraph.run_query(@graph_id, @network_ingest_query, %{
                 "that" => @network_record
               })

      assert :ok = Testing.wait_for_quiescence(@graph_id)
      assert Enum.map(node_ids, &NodeRouter.get_node_snapshot(@graph_id, &1)) == before
    end
  end
end
