defmodule StreamingGraph.Testing.Tier0Queries do
  @moduledoc """
  The tier-0 example queries from docs/ARCHITECTURE.md, shared by tests that
  execute them (ingest, write acceptance, recipe acceptance).

  The decypher tests keep their own verbatim copies instead: they test the
  literal query text, so sharing would hide a fixture change behind the
  module. Here the text is the fixture, not the subject.
  """

  @doc "Section 10.2 endpoint ingest query, verbatim from the spec."
  @spec endpoint_ingest_query() :: String.t()
  def endpoint_ingest_query do
    ~S"""
    MATCH (process), (event), (object)
    WHERE id(process) = idFrom("process", $that.pid)
      AND id(event) = idFrom("endpoint_event", $that)
      AND id(object) = idFrom("object", $that.object)
    SET process:Process, process.pid = $that.pid,
        event:EndpointEvent, event.type = $that.event_type, event.time = $that.time,
        object.data = $that.object
    CREATE (process)-[:EVENT]->(event)-[:EVENT]->(object)
    """
  end

  @doc "Section 10.2 network ingest query, verbatim from the spec."
  @spec network_ingest_query() :: String.t()
  def network_ingest_query do
    ~S"""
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
  end
end
