defmodule StreamingGraph.Cypher.StandingQueryLoweringTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Parser.OpenCypherPort
  alias StreamingGraph.StandingQuery.Patterns

  @port_manifest "tools/cypher_ast_port_open_cypher/Cargo.toml"

  @tier0_standing_query """
  MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
        (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
  WHERE write_event.type = "WRITE" AND read_event.type = "READ"
    AND delete_event.type = "DELETE" AND send_event.type = "SEND"
  RETURN DISTINCT id(file) AS fileId
  """

  @tier0_enrichment_query """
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
       "http://localhost/#" + text.urlencode("id(file)='" + strId(file) + "'") AS url
  RETURN url
  """

  setup_all do
    executable_path = build_port_executable!()
    %{executable_path: executable_path}
  end

  test "lowers the tier-0 standing query to the exfiltration pattern", %{
    executable_path: executable_path
  } do
    assert {:ok, standing_query} =
             Cypher.parse_and_lower_standing_query(@tier0_standing_query,
               parser: OpenCypherPort,
               parser_opts: [executable_path: executable_path],
               standing_query_id: "exfiltration",
               name: "exfiltration"
             )

    assert standing_query == Patterns.exfiltration()
  end

  test "returns an explicit error for an unsupported non-standing-query shape", %{
    executable_path: executable_path
  } do
    assert {:error, error} =
             Cypher.parse_and_lower_standing_query(@tier0_enrichment_query,
               parser: OpenCypherPort,
               parser_opts: [executable_path: executable_path]
             )

    assert error.reason == :unsupported_standing_query_shape
    assert is_binary(error.message)
  end

  test "returns an explicit error for invalid cypher syntax", %{executable_path: executable_path} do
    assert {:error, error} =
             Cypher.parse_and_lower_standing_query("MATC (n) RETURN n",
               parser: OpenCypherPort,
               parser_opts: [executable_path: executable_path]
             )

    assert error.reason == :syntax
    assert is_binary(error.message)
  end

  defp build_port_executable! do
    manifest_path = Path.expand(@port_manifest)
    project_directory = Path.dirname(manifest_path)

    {output, status} =
      System.cmd(
        "cargo",
        ["build", "--manifest-path", manifest_path],
        cd: project_directory,
        stderr_to_stdout: true
      )

    assert status == 0, "cargo build failed:\n#{output}"

    Path.join([project_directory, "target", "debug", "cypher_ast_port_open_cypher"])
  end
end
