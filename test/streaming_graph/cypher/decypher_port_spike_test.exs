defmodule StreamingGraph.Cypher.DecypherPortSpikeTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @fixtures_dir "test/fixtures/cypher_ast_port"
  @port_manifest "tools/cypher_ast_port/Cargo.toml"

  @tier0_queries %{
    "tier0_ingest_endpoint_event" => """
    MATCH (process), (event), (object)
    WHERE id(process) = idFrom("process", $that.pid)
      AND id(event) = idFrom("endpoint_event", $that)
      AND id(object) = idFrom("object", $that.object)
    SET process:Process, process.pid = $that.pid,
        event:EndpointEvent, event.type = $that.event_type, event.time = $that.time,
        object.data = $that.object
    CREATE (process)-[:EVENT]->(event)-[:EVENT]->(object)
    """,
    "tier0_ingest_network_event" => """
    MATCH (source), (destination), (event)
    WHERE id(source) = idFrom("endpoint", $that.src_ip + ":" + $that.src_port)
      AND id(destination) = idFrom("endpoint", $that.dst_ip + ":" + $that.dst_port)
      AND id(event) = idFrom("network_event", $that)
    SET source.address = $that.src_ip + ":" + $that.src_port, source:Endpoint,
        destination.address = $that.dst_ip + ":" + $that.dst_port, destination:Endpoint,
        event.proto = $that.proto, event.time = $that.time, event.detail = $that.detail,
        event:NetworkTraffic
    CREATE (source)-[:NET_TRAFFIC]->(event)-[:NET_TRAFFIC]->(destination)
    """,
    "tier0_standing_query" => """
    MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
          (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
    WHERE write_event.type = "WRITE" AND read_event.type = "READ"
      AND delete_event.type = "DELETE" AND send_event.type = "SEND"
    RETURN DISTINCT id(file) AS fileId
    """,
    "tier0_enrichment_query" => """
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
  }

  @construct_queries %{
    "construct_dotted_function_name" => ~s|RETURN `text.urlencode`("x") AS encoded|,
    "construct_parameter_property_access" => "RETURN $that.pid AS process_id",
    "construct_set_label" => "MATCH (n) SET n:Person RETURN n",
    "construct_chained_create" => "MATCH (a), (b), (c) CREATE (a)-[:R]->(b)-[:R]->(c)",
    "construct_return_distinct_as" => "MATCH (n) RETURN DISTINCT id(n) AS nodeId",
    "construct_string_plus" => ~s|RETURN "a" + ":" + "b" AS value|,
    "construct_number_literal" => "MATCH (n) WHERE n.count = 42 AND n.ratio = 1.5 RETURN n",
    "construct_boolean_literal" =>
      "MATCH (n) WHERE n.active = true AND n.deleted = false RETURN n",
    "construct_less_than" => "MATCH (n) WHERE n.time < n.limit RETURN n",
    "construct_or" => ~s|MATCH (n) WHERE n.status = "open" OR n.status = "closed" RETURN n|,
    "construct_not" => "MATCH (n) WHERE NOT n.active RETURN n",
    "construct_is_null" => "MATCH (n) WHERE n.x IS NULL RETURN n",
    "construct_is_not_null" => "MATCH (n) WHERE n.x IS NOT NULL RETURN n",
    "construct_bare_parameter" => "MATCH (n) WHERE n.tenant = $that RETURN n"
  }

  test "tier-0 and construct checklist fixtures match the decypher port golden JSON" do
    executable = build_port_executable!()

    for {name, query} <- Map.merge(@tier0_queries, @construct_queries) do
      response_payload = parse_with_port!(executable, query)
      golden_path = Path.join(@fixtures_dir, "#{name}.json")

      if System.get_env("UPDATE_GOLDEN") == "1" do
        File.write!(golden_path, Jason.Formatter.pretty_print(response_payload) <> "\n")
      end

      assert File.exists?(golden_path),
             "missing golden fixture #{golden_path}; run with UPDATE_GOLDEN=1 to generate it"

      expected = golden_path |> File.read!() |> Jason.decode!()

      assert Jason.decode!(response_payload) == expected,
             "golden fixture drifted for #{name}; run with UPDATE_GOLDEN=1 to regenerate"
    end
  end

  test "the port rejects a raw non-JSON payload with an error response" do
    executable = build_port_executable!()

    response = executable |> request_with_port!("MATCH (n) RETURN n") |> Jason.decode!()

    assert %{"ok" => false, "error" => %{"kind" => "internal", "message" => message}} = response
    assert message =~ "expected value"
  end

  # Builds the spike port binary and returns its executable path.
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

    Path.join([project_directory, "target", "debug", "cypher_ast_port"])
  end

  # Sends one query to the port using 4-byte big-endian packet framing and returns the raw JSON response payload.
  defp parse_with_port!(executable_path, query_text) do
    request_with_port!(executable_path, Jason.encode!(%{op: "parse", query: query_text}))
  end

  # Sends one raw request payload (4-byte length framing) and returns the raw response payload.
  defp request_with_port!(executable_path, request_payload) do
    port =
      Port.open({:spawn_executable, String.to_charlist(executable_path)}, [
        :binary,
        {:packet, 4},
        :exit_status
      ])

    true = Port.command(port, request_payload)

    response =
      receive do
        {^port, {:data, payload}} -> payload
      after
        15_000 -> flunk("timed out waiting for cypher_ast_port response")
      end

    Port.close(port)
    response
  end
end
