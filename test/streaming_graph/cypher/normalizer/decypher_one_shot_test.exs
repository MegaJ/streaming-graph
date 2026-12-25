defmodule StreamingGraph.Cypher.Normalizer.Decypher.OneShotTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.Cypher.Normalizer.Decypher.OneShot
  alias StreamingGraph.Cypher.Parsed
  alias StreamingGraph.Cypher.Parser.DecypherPort
  alias StreamingGraph.OneShot.Plan

  # The two ingest queries and the enrichment query of section 10.2, verbatim.
  @tier0_ingest_endpoint_event ~S"""
  MATCH (process), (event), (object)
  WHERE id(process) = idFrom("process", $that.pid)
    AND id(event) = idFrom("endpoint_event", $that)
    AND id(object) = idFrom("object", $that.object)
  SET process:Process, process.pid = $that.pid,
      event:EndpointEvent, event.type = $that.event_type, event.time = $that.time,
      object.data = $that.object
  CREATE (process)-[:EVENT]->(event)-[:EVENT]->(object)
  """

  @tier0_ingest_network_event ~S"""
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

  @tier0_enrichment_query ~S"""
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

  describe "SET clauses (rule 7)" do
    test "lowers a property assignment into a set_property step" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $id SET n.x = 1 RETURN n")

      assert steps == [
               {:anchor, "n", {:node_id, %Expression.Parameter{name: "id"}}},
               {:set_property, "n", "x", %Expression.Literal{value: 1}},
               {:project, [{nil, %Expression.Variable{name: "n"}}], false}
             ]
    end

    test "lowers a label item into a set_label step" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $id SET n:Person RETURN n")

      assert steps == [
               {:anchor, "n", {:node_id, %Expression.Parameter{name: "id"}}},
               {:set_label, "n", "Person"},
               {:project, [{nil, %Expression.Variable{name: "n"}}], false}
             ]
    end

    test "lowers SET items in item order" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $id SET n.y = 1, n:Person RETURN n")

      assert [
               {:anchor, "n", {:node_id, %Expression.Parameter{name: "id"}}},
               {:set_property, "n", "y", %Expression.Literal{value: 1}},
               {:set_label, "n", "Person"},
               {:project, [_items], false}
             ] = steps
    end

    test "lowers each label of a multi-label item into its own set_label step" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $id SET n:A:B RETURN n")

      assert [
               {:anchor, "n", {:node_id, %Expression.Parameter{name: "id"}}},
               {:set_label, "n", "A"},
               {:set_label, "n", "B"},
               {:project, [_items], false}
             ] = steps
    end

    test "rejects an increment assignment naming the form" do
      set_item = %{
        "Property" => %{
          "property" => property_lookup_ast("n", "x"),
          "value" => %{"Literal" => %{"Number" => %{"value" => %{"Integer" => 1}}}},
          "operator" => "Add"
        }
      }

      match = %{
        "optional" => false,
        "where_clause" => nil,
        "pattern" => %{"parts" => [named_node("n") |> path_with_chains([])]}
      }

      assert {:error, %Error{kind: :unsupported, message: message}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [
                     %{"Reading" => %{"Match" => match}},
                     set_clause([set_item])
                   ],
                   body: %{"Return" => %{"items" => [return_variable_item("n")], "star" => false}}
                 )
               )

      assert message =~ "operator other than ="
    end

    test "rejects assigning a variable" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $id SET n = {x: 1} RETURN n")

      assert message =~ "assign a variable"
    end

    test "rejects a dynamic property key" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $id SET n[$key] = 1 RETURN n")

      assert message =~ "dynamic property key"
    end

    test "rejects a dynamic label" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $id SET n:$(e) RETURN n")

      assert message =~ "static label"
    end

    test "rejects setting a property on a non-variable expression" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $id SET n.a.b = 1 RETURN n")

      assert message =~ "not variables"
    end
  end

  describe "CREATE clauses (rule 8)" do
    test "lowers a relationship into a create_edge step" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[:R]->(b)
               RETURN a
               """)

      assert steps == [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:anchor, "b", {:node_id, %Expression.Parameter{name: "bId"}}},
               {:create_edge, "a", "R", "b"},
               {:project, [{nil, %Expression.Variable{name: "a"}}], false}
             ]
    end

    test "follows the written direction: a left arrow creates from the right node" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)<-[:R]-(b)
               RETURN a
               """)

      assert {:create_edge, "b", "R", "a"} in steps
    end

    test "lowers a chain into create_edge steps in path order" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (a), (b), (c)
               WHERE id(a) = $aId AND id(b) = $bId AND id(c) = $cId
               CREATE (a)-[:R]->(b)-[:S]->(c)
               RETURN a
               """)

      assert [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:anchor, "b", {:node_id, %Expression.Parameter{name: "bId"}}},
               {:anchor, "c", {:node_id, %Expression.Parameter{name: "cId"}}},
               {:create_edge, "a", "R", "b"},
               {:create_edge, "b", "S", "c"},
               {:project, [{nil, %Expression.Variable{name: "a"}}], false}
             ] = steps
    end

    test "lowers a bound bare node into no steps" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (a) WHERE id(a) = $aId CREATE (a) RETURN a")

      assert steps == [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:project, [{nil, %Expression.Variable{name: "a"}}], false}
             ]
    end

    test "flushes the MATCH expansion before checking the CREATE endpoints" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (a)-[:R]->(b)
               WHERE id(a) = $aId
               CREATE (a)-[:S]->(b)
               RETURN a
               """)

      assert steps == [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:expand, "a", :outgoing, "R", "b"},
               {:create_edge, "a", "S", "b"},
               {:project, [{nil, %Expression.Variable{name: "a"}}], false}
             ]
    end

    test "rejects an unbound endpoint naming the constraint" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("""
               MATCH (a)
               WHERE id(a) = $aId
               CREATE (a)-[:R]->(b)
               RETURN a
               """)

      assert message =~ "unbound"
    end

    test "rejects a bare node with an unbound variable" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("CREATE (n)")

      assert message =~ "unbound"
    end

    test "rejects labels on a CREATE node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[:R]->(b:Foo)
               RETURN a
               """)

      assert message =~ "labels"
    end

    test "rejects a property map on a CREATE node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[:R]->(b {x: 1})
               RETURN a
               """)

      assert message =~ "property maps in CREATE patterns"
    end

    test "rejects a relationship variable" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[r:R]->(b)
               RETURN a
               """)

      assert message =~ "relationship variables"
    end

    test "rejects an undirected relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[:R]-(b)
               RETURN a
               """)

      assert message =~ "relationship direction"
    end

    test "rejects an untyped relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-->(b)
               RETURN a
               """)

      assert message =~ "typed relationship"
    end

    test "rejects INSERT naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("INSERT (a)-[:R]->(b)")

      assert message =~ "INSERT"
    end
  end

  describe "WITH and multi-part queries (rule 1)" do
    test "chains a multi-part query into one plan with a project step per projection" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               lower_one_shot("MATCH (n) WITH n AS m RETURN m")

      assert steps == [
               {:anchor, "n", :scan},
               {:project, [{"m", %Expression.Variable{name: "n"}}], false},
               {:project, [{nil, %Expression.Variable{name: "m"}}], false}
             ]

      assert columns == ["m"]
    end

    test "chains three parts into one plan" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (n)
               WITH n AS a
               MATCH (m)
               WITH a, m AS b
               RETURN b
               """)

      assert steps == [
               {:anchor, "n", :scan},
               {:project, [{"a", %Expression.Variable{name: "n"}}], false},
               {:anchor, "m", :scan},
               {:project,
                [{nil, %Expression.Variable{name: "a"}}, {"b", %Expression.Variable{name: "m"}}],
                false},
               {:project, [{nil, %Expression.Variable{name: "b"}}], false}
             ]
    end

    test "sets distinct? on the WITH project only" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (n) WITH DISTINCT n RETURN n")

      assert [
               {:anchor, "n", :scan},
               {:project, [_items], true},
               {:project, [_return_items], false}
             ] = steps
    end

    test "lowers a WHERE attached to WITH into a filter after the project" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot(~s|MATCH (n) WITH n WHERE n.x = 1 RETURN n|)

      assert [
               {:anchor, "n", :scan},
               {:project, [_items], false},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{base: %Expression.Variable{name: "n"}, key: "x"},
                  right: %Expression.Literal{value: 1}
                }},
               {:project, [_return_items], false}
             ] = steps
    end

    test "rejects WITH * naming the form" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) WITH * RETURN n")

      assert message =~ "WITH *"
    end

    test "rejects WITH written as LET naming the form" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) LET n = m RETURN n")

      assert message =~ "LET"
    end

    test "rejects ORDER BY on WITH naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) WITH n ORDER BY n.x RETURN n")

      assert message =~ "ORDER BY"
    end

    test "still rejects unsupported clauses after a WITH" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) WITH n DELETE n RETURN n")

      assert message =~ "DELETE"
    end
  end

  describe "documented queries (section 10.2)" do
    test "lowers the endpoint-event ingest query to its documented plan" do
      assert {:ok, %Plan{steps: steps, columns: []}} =
               lower_one_shot(@tier0_ingest_endpoint_event)

      assert steps == [
               {:anchor, "process", {:node_id, id_from("process", that_property("pid"))}},
               {:anchor, "event",
                {:node_id, id_from("endpoint_event", %Expression.Parameter{name: "that"})}},
               {:anchor, "object", {:node_id, id_from("object", that_property("object"))}},
               {:set_label, "process", "Process"},
               {:set_property, "process", "pid", that_property("pid")},
               {:set_label, "event", "EndpointEvent"},
               {:set_property, "event", "type", that_property("event_type")},
               {:set_property, "event", "time", that_property("time")},
               {:set_property, "object", "data", that_property("object")},
               {:create_edge, "process", "EVENT", "event"},
               {:create_edge, "event", "EVENT", "object"}
             ]
    end

    test "lowers the network-event ingest query to its documented plan" do
      assert {:ok, %Plan{steps: steps, columns: []}} =
               lower_one_shot(@tier0_ingest_network_event)

      source_address =
        add(
          add(that_property("src_ip"), %Expression.Literal{value: ":"}),
          that_property("src_port")
        )

      destination_address =
        add(
          add(that_property("dst_ip"), %Expression.Literal{value: ":"}),
          that_property("dst_port")
        )

      assert steps == [
               {:anchor, "source", {:node_id, id_from("endpoint", source_address)}},
               {:anchor, "destination", {:node_id, id_from("endpoint", destination_address)}},
               {:anchor, "event",
                {:node_id, id_from("network_event", %Expression.Parameter{name: "that"})}},
               {:set_property, "source", "address", source_address},
               {:set_label, "source", "Endpoint"},
               {:set_property, "destination", "address", destination_address},
               {:set_label, "destination", "Endpoint"},
               {:set_property, "event", "proto", that_property("proto")},
               {:set_property, "event", "time", that_property("time")},
               {:set_property, "event", "detail", that_property("detail")},
               {:set_label, "event", "NetworkTraffic"},
               {:create_edge, "source", "NET_TRAFFIC", "event"},
               {:create_edge, "event", "NET_TRAFFIC", "destination"}
             ]
    end

    test "lowers the enrichment query to its documented plan" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               lower_one_shot(@tier0_enrichment_query)

      property_expression = fn variable, key ->
        %Expression.Property{base: %Expression.Variable{name: variable}, key: key}
      end

      type_filter = fn variable, value ->
        %Expression.Binary{
          operator: :eq,
          left: property_expression.(variable, "type"),
          right: %Expression.Literal{value: value}
        }
      end

      time_filter = fn left_variable, right_variable ->
        %Expression.Binary{
          operator: :lt,
          left: property_expression.(left_variable, "time"),
          right: property_expression.(right_variable, "time")
        }
      end

      url_expression =
        add(
          %Expression.Literal{value: "http://localhost/#"},
          %Expression.Function{
            name: "text.urlencode",
            arguments: [
              add(
                add(
                  %Expression.Literal{value: "id(file)='"},
                  %Expression.Function{
                    name: "strId",
                    arguments: [%Expression.Variable{name: "file"}]
                  }
                ),
                %Expression.Literal{value: "'"}
              )
            ]
          }
        )

      assert steps == [
               {:anchor, "file",
                {:node_id,
                 %Expression.Property{
                   base: %Expression.Parameter{name: "that"},
                   key: "fileId"
                 }}},
               {:expand, "file", :incoming, "EVENT", "write_event"},
               {:filter, type_filter.("write_event", "WRITE")},
               {:expand, "file", :incoming, "EVENT", "read_event"},
               {:filter, type_filter.("read_event", "READ")},
               {:filter, time_filter.("write_event", "read_event")},
               {:expand, "read_event", :incoming, "EVENT", "process"},
               {:expand, "file", :incoming, "EVENT", "delete_event"},
               {:filter, type_filter.("delete_event", "DELETE")},
               {:filter, time_filter.("read_event", "delete_event")},
               {:expand, "delete_event", :incoming, "EVENT", "process"},
               {:expand, "process", :outgoing, "EVENT", "send_event"},
               {:filter, type_filter.("send_event", "SEND")},
               {:filter, time_filter.("read_event", "send_event")},
               {:expand, "send_event", :outgoing, "EVENT", "destination"},
               {:expand, "write_event", :incoming, "EVENT", "writer"},
               {:create_edge, "write_event", "NEXT", "read_event"},
               {:create_edge, "read_event", "NEXT", "send_event"},
               {:create_edge, "send_event", "NEXT", "delete_event"},
               {:project,
                [
                  {nil, %Expression.Variable{name: "file"}},
                  {nil, %Expression.Variable{name: "process"}},
                  {nil, %Expression.Variable{name: "destination"}},
                  {"url", url_expression}
                ], false},
               {:project, [{nil, %Expression.Variable{name: "url"}}], false}
             ]

      assert columns == ["url"]
    end
  end

  describe "unsupported clause rejection" do
    test "rejects DELETE naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) DELETE n")

      assert message =~ "DELETE"
    end

    test "rejects MERGE naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) MERGE (m) RETURN n")

      assert message =~ "MERGE"
    end

    test "rejects UNWIND naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("UNWIND [1, 2] AS x RETURN x")

      assert message =~ "UNWIND"
    end

    test "rejects CALL naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) CALL recentNodes(1) RETURN n")

      assert message =~ "CALL"
    end

    test "rejects OPTIONAL MATCH naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) OPTIONAL MATCH (m) RETURN n")

      assert message =~ "OPTIONAL MATCH"
    end

    test "rejects RETURN * naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) RETURN *")

      assert message =~ "RETURN *"
    end

    test "rejects ORDER BY, SKIP, and LIMIT naming the constructs" do
      for {query_text, construct} <- [
            {"MATCH (n) RETURN n ORDER BY n.x", "ORDER BY"},
            {"MATCH (n) RETURN n SKIP 1", "SKIP"},
            {"MATCH (n) RETURN n LIMIT 2", "LIMIT"}
          ] do
        assert {:error, %Error{kind: :unsupported, message: message}} = lower_one_shot(query_text)
        assert message =~ construct
      end
    end

    test "rejects a UNION naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n) RETURN n UNION MATCH (m) RETURN m")

      assert message =~ "UNION"
    end
  end

  describe "supported query shape" do
    test "accepts a MATCH with WHERE and RETURN [DISTINCT] and yields a plan" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot(~s|MATCH (n) WHERE n.x = "WRITE" RETURN DISTINCT n|)

      assert steps == [
               {:anchor, "n", :scan},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{base: %Expression.Variable{name: "n"}, key: "x"},
                  right: %Expression.Literal{value: "WRITE"}
                }},
               {:project, [{nil, %Expression.Variable{name: "n"}}], true}
             ]
    end
  end

  describe "anchoring (rule 4)" do
    test "anchors a variable from an id() = expr conjunct" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (file) WHERE id(file) = $that.fileId RETURN file")

      assert steps == [
               {:anchor, "file",
                {:node_id,
                 %Expression.Property{base: %Expression.Parameter{name: "that"}, key: "fileId"}}},
               {:project, [{nil, %Expression.Variable{name: "file"}}], false}
             ]
    end

    test "anchors a variable from an expr = id() conjunct" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (file) WHERE $that.fileId = id(file) RETURN file")

      assert steps == [
               {:anchor, "file",
                {:node_id,
                 %Expression.Property{base: %Expression.Parameter{name: "that"}, key: "fileId"}}},
               {:project, [{nil, %Expression.Variable{name: "file"}}], false}
             ]
    end

    test "anchors several variables from several id() conjuncts" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (source), (destination)
               WHERE id(source) = $that.src AND id(destination) = $that.dst
               RETURN source
               """)

      assert steps == [
               {:anchor, "source",
                {:node_id,
                 %Expression.Property{
                   base: %Expression.Parameter{name: "that"},
                   key: "src"
                 }}},
               {:anchor, "destination",
                {:node_id,
                 %Expression.Property{
                   base: %Expression.Parameter{name: "that"},
                   key: "dst"
                 }}},
               {:project, [{nil, %Expression.Variable{name: "source"}}], false}
             ]
    end

    test "keeps a second id() conjunct on an anchored variable as a filter" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (file)
               WHERE id(file) = $that.fileId AND id(file) = file.recorded
               RETURN file
               """)

      assert steps == [
               {:anchor, "file",
                {:node_id,
                 %Expression.Property{base: %Expression.Parameter{name: "that"}, key: "fileId"}}},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Function{
                    name: "id",
                    arguments: [%Expression.Variable{name: "file"}]
                  },
                  right: %Expression.Property{
                    base: %Expression.Variable{name: "file"},
                    key: "recorded"
                  }
                }},
               {:project, [{nil, %Expression.Variable{name: "file"}}], false}
             ]
    end

    test "rejects a filter referencing a variable no pattern binds" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot(~s|MATCH (n) WHERE m.x = "WRITE" RETURN n|)

      assert message =~ "unbound variable m"
    end
  end

  describe "scanning (rule 5 fallback)" do
    test "scans an unanchored variable in pattern order" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot(~s|MATCH (n), (m) WHERE n.x = "WRITE" RETURN n|)

      assert steps == [
               {:anchor, "n", :scan},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{base: %Expression.Variable{name: "n"}, key: "x"},
                  right: %Expression.Literal{value: "WRITE"}
                }},
               {:anchor, "m", :scan},
               {:project, [{nil, %Expression.Variable{name: "n"}}], false}
             ]
    end
  end

  describe "filter placement (rule 6)" do
    test "places each filter immediately after the step that binds its last variable" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId AND a.y = 1 AND b.z = 2
               RETURN b
               """)

      assert steps == [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{base: %Expression.Variable{name: "a"}, key: "y"},
                  right: %Expression.Literal{value: 1}
                }},
               {:anchor, "b", {:node_id, %Expression.Parameter{name: "bId"}}},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{base: %Expression.Variable{name: "b"}, key: "z"},
                  right: %Expression.Literal{value: 2}
                }},
               {:project, [{nil, %Expression.Variable{name: "b"}}], false}
             ]
    end

    test "places a cross-variable filter after the last variable it references binds" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND b.z = 2 AND a.y < b.z
               RETURN b
               """)

      assert [
               {:anchor, "a", {:node_id, _a_id}},
               {:anchor, "b", :scan},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{base: %Expression.Variable{name: "b"}, key: "z"},
                  right: %Expression.Literal{value: 2}
                }},
               {:filter, %Expression.Binary{operator: :lt}},
               {:project, [{nil, %Expression.Variable{name: "b"}}], false}
             ] = steps
    end
  end

  describe "label filters (rule 3)" do
    test "turns labels in a MATCH pattern into HasLabel filter expressions" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (n:Process) WHERE id(n) = $that.fileId RETURN n")

      assert steps == [
               {:anchor, "n",
                {:node_id,
                 %Expression.Property{base: %Expression.Parameter{name: "that"}, key: "fileId"}}},
               {:filter, %Expression.HasLabel{variable: "n", label: "Process"}},
               {:project, [{nil, %Expression.Variable{name: "n"}}], false}
             ]
    end

    test "places a label filter before the WHERE filters on the same variable" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot(~s|MATCH (n:Process) WHERE n.x = "WRITE" RETURN n|)

      assert [
               {:anchor, "n", :scan},
               {:filter, %Expression.HasLabel{}},
               {:filter, %Expression.Binary{operator: :eq}},
               {:project, [{nil, %Expression.Variable{name: "n"}}], false}
             ] = steps
    end
  end

  describe "expansion (rule 5)" do
    test "lowers the enrichment query's MATCH pattern in edge text order" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (writer)-[:EVENT]->(write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event)<-[:EVENT]-(process),
                     (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)-[:EVENT]->(destination)
               WHERE id(file) = $that.fileId
                 AND write_event.type = "WRITE" AND read_event.type = "READ"
                 AND delete_event.type = "DELETE" AND send_event.type = "SEND"
                 AND write_event.time < read_event.time
                 AND read_event.time < delete_event.time
                 AND read_event.time < send_event.time
               RETURN id(file)
               """)

      property_expression = fn variable, key ->
        %Expression.Property{base: %Expression.Variable{name: variable}, key: key}
      end

      type_filter = fn variable, value ->
        %Expression.Binary{
          operator: :eq,
          left: property_expression.(variable, "type"),
          right: %Expression.Literal{value: value}
        }
      end

      time_filter = fn left_variable, right_variable ->
        %Expression.Binary{
          operator: :lt,
          left: property_expression.(left_variable, "time"),
          right: property_expression.(right_variable, "time")
        }
      end

      assert steps == [
               {:anchor, "file",
                {:node_id,
                 %Expression.Property{
                   base: %Expression.Parameter{name: "that"},
                   key: "fileId"
                 }}},
               {:expand, "file", :incoming, "EVENT", "write_event"},
               {:filter, type_filter.("write_event", "WRITE")},
               {:expand, "file", :incoming, "EVENT", "read_event"},
               {:filter, type_filter.("read_event", "READ")},
               {:filter, time_filter.("write_event", "read_event")},
               {:expand, "read_event", :incoming, "EVENT", "process"},
               {:expand, "file", :incoming, "EVENT", "delete_event"},
               {:filter, type_filter.("delete_event", "DELETE")},
               {:filter, time_filter.("read_event", "delete_event")},
               {:expand, "delete_event", :incoming, "EVENT", "process"},
               {:expand, "process", :outgoing, "EVENT", "send_event"},
               {:filter, type_filter.("send_event", "SEND")},
               {:filter, time_filter.("read_event", "send_event")},
               {:expand, "send_event", :outgoing, "EVENT", "destination"},
               {:expand, "write_event", :incoming, "EVENT", "writer"},
               {:project,
                [
                  {nil,
                   %Expression.Function{
                     name: "id",
                     arguments: [%Expression.Variable{name: "file"}]
                   }}
                ], false}
             ]
    end

    test "checks an edge with both endpoints bound instead of rebinding" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (a)-[:R]->(b), (b)-[:R]->(a)
               WHERE id(a) = $aId
               RETURN a
               """)

      assert steps == [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:expand, "a", :outgoing, "R", "b"},
               {:expand, "b", :outgoing, "R", "a"},
               {:project, [{nil, %Expression.Variable{name: "a"}}], false}
             ]
    end

    test "scans an unreachable variable and expands from it" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (a)-[:R]->(b), (c)-[:S]->(d)
               WHERE id(a) = $aId
               RETURN d
               """)

      assert steps == [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:expand, "a", :outgoing, "R", "b"},
               {:anchor, "c", :scan},
               {:expand, "c", :outgoing, "S", "d"},
               {:project, [{nil, %Expression.Variable{name: "d"}}], false}
             ]
    end

    test "expands from the bound endpoint whatever side it is on" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (a)-[:R]->(b)
               WHERE id(b) = $bId
               RETURN a
               """)

      assert steps == [
               {:anchor, "b", {:node_id, %Expression.Parameter{name: "bId"}}},
               {:expand, "b", :incoming, "R", "a"},
               {:project, [{nil, %Expression.Variable{name: "a"}}], false}
             ]
    end
  end

  describe "projection (rule 9)" do
    test "lowers RETURN items into one project step with distinct?" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               lower_one_shot("""
               MATCH (n)
               WHERE id(n) = $that.fileId
               RETURN DISTINCT n
               """)

      assert [
               {:anchor, "n", {:node_id, _file_id}},
               {:project, [{nil, %Expression.Variable{name: "n"}}], true}
             ] = steps

      assert columns == ["n"]
    end

    test "keeps DISTINCT off when RETURN is not distinct" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $that.fileId RETURN n")

      assert [{:anchor, "n", {:node_id, _file_id}}, {:project, [_items], false}] = steps
    end

    test "names the column after the alias when present" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               lower_one_shot("""
               MATCH (n)
               WHERE id(n) = $that.fileId
               RETURN DISTINCT id(n) AS nodeId
               """)

      assert [
               {:anchor, "n", {:node_id, _file_id}},
               {:project, [{"nodeId", %Expression.Function{name: "id"}}], true}
             ] = steps

      assert columns == ["nodeId"]
    end

    test "names a variable column after the variable" do
      assert {:ok, %Plan{columns: columns}} =
               lower_one_shot("MATCH (n) WHERE id(n) = $that.fileId RETURN n")

      assert columns == ["n"]
    end

    test "names an unaliased expression column after its source text" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               lower_one_shot("""
               MATCH (n)
               WHERE id(n) = $that.fileId
               RETURN strId(n)
               """)

      assert [
               {:anchor, "n", {:node_id, _file_id}},
               {:project, [{nil, %Expression.Function{name: "strId"}}], false}
             ] = steps

      assert columns == ["strId(n)"]
    end

    test "orders several items' columns in query order" do
      assert {:ok, %Plan{columns: columns}} =
               lower_one_shot("""
               MATCH (n)
               WHERE id(n) = $that.fileId
               RETURN n, id(n) AS ident
               """)

      assert columns == ["n", "ident"]
    end
  end

  describe "pattern rejection" do
    test "rejects an anonymous node with the shared pattern error" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R]->() RETURN a")

      assert message =~ "named node variable"
    end

    test "rejects a property map in a pattern node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n {a: 1}) RETURN n")

      assert message =~ "property maps in MATCH patterns"
    end

    test "rejects inline WHERE in a pattern node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (n WHERE n.x = 1) RETURN n")

      assert message =~ "inline WHERE in MATCH patterns"
    end

    test "rejects a relationship variable" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[r:R]->(b) RETURN a")

      assert message =~ "relationship variables"
    end

    test "rejects a variable-length relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R*1..2]->(b) RETURN a")

      assert message =~ "variable-length relationships"
    end

    test "rejects a relationship property map" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R {x: 1}]->(b) RETURN a")

      assert message =~ "relationship property maps"
    end

    test "rejects inline WHERE on a relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R WHERE a.x = 1]->(b) RETURN a")

      assert message =~ "inline WHERE on relationships"
    end

    test "rejects an untyped relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-->(b) RETURN a")

      assert message =~ "typed relationship"
    end

    test "rejects an undirected relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:R]-(b) RETURN a")

      assert message =~ "relationship direction"
    end

    test "rejects a multi-type relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot("MATCH (a)-[:A|B]->(b) RETURN a")

      assert message =~ "typed relationship"
    end
  end

  describe "malformed decypher AST rejection" do
    test "rejects an AST without statements" do
      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(%{})
    end

    test "rejects a UNION body" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               normalize_hand_built(%{"statements" => [%{"body" => %{"Union" => %{}}}]})

      assert message =~ "UNION"
    end

    test "rejects an unrecognized query body" do
      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(%{"statements" => [%{"body" => %{"Mystery" => %{}}}]})
    end

    test "rejects an unrecognized clause kind" do
      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(single_part_ast(clauses: [%{"Mystery" => %{}}], body: "None"))
    end

    test "rejects a MATCH clause without a pattern" do
      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [%{"Reading" => %{"Match" => %{"optional" => false}}}],
                   body: "None"
                 )
               )
    end

    test "rejects a pattern part that is not a path" do
      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [match_clause(pattern_parts: [%{"mystery" => 1}])],
                   body: "None"
                 )
               )
    end

    test "rejects a chain that is not a relationship chain" do
      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [match_clause(path: named_node("n") |> path_with_chains([%{}]))],
                   body: "None"
                 )
               )
    end

    test "rejects a non-static label" do
      node = named_node("n") |> Map.put("labels", [%{"Dynamic" => %{"name" => "X"}}])

      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [
                     match_clause(
                       path: named_node("n") |> path_with_chains([]) |> with_start(node)
                     )
                   ],
                   body: "None"
                 )
               )
    end

    test "rejects a MATCH clause without a where_clause key" do
      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [match_clause(path: named_node("n") |> path_with_chains([]))],
                   body: "None"
                 )
               )
    end

    test "rejects GROUP BY" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [],
                   body: %{
                     "Return" => %{"items" => [return_variable_item("n")], "group_by" => %{}}
                   }
                 )
               )

      assert message =~ "GROUP BY"
    end

    test "rejects a RETURN item without an expression" do
      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [],
                   body: %{"Return" => %{"items" => [%{"alias" => nil}]}}
                 )
               )
    end

    test "rejects a RETURN item with a malformed alias" do
      assert {:error, %Error{kind: :unsupported}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [],
                   body: %{
                     "Return" => %{
                       "items" => [
                         %{"expression" => variable_ast("n"), "alias" => %{"name" => 1}}
                       ]
                     }
                   }
                 )
               )
    end

    test "halts on the first malformed RETURN item after a valid one" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               normalize_hand_built(
                 single_part_ast(
                   clauses: [],
                   body: %{
                     "Return" => %{
                       "items" => [return_variable_item("n"), %{"alias" => nil}]
                     }
                   }
                 )
               )

      assert message =~ "RETURN item"
    end

    test "rejects an update-only query's missing RETURN gracefully" do
      assert {:ok, %Plan{steps: [], columns: []}} =
               normalize_hand_built(single_part_ast(clauses: [], body: "None"))
    end
  end

  describe "filter placement of every expression kind" do
    test "places NOT, IS NULL, and parameter filters and computes their variables" do
      assert {:ok, %Plan{steps: steps}} =
               lower_one_shot("""
               MATCH (n)
               WHERE NOT n.flag AND n.x IS NULL AND $that.mark
               RETURN n
               """)

      assert [
               {:filter, %Expression.Property{base: %Expression.Parameter{name: "that"}}},
               {:anchor, "n", :scan},
               {:filter, %Expression.Not{}},
               {:filter, %Expression.IsNull{}},
               {:project, [_items], false}
             ] = steps
    end

    test "halts on a filter whose variable no step binds after a valid one" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               lower_one_shot(~s|MATCH (n) WHERE n.x = 1 AND m.y = 2 RETURN n|)

      assert message =~ "unbound variable m"
    end
  end

  # Parses a query and lowers it through the one-shot normalizer.
  defp lower_one_shot(query_text) do
    with {:ok, parsed} <- DecypherPort.parse(query_text) do
      OneShot.normalize_one_shot_query(parsed)
    end
  end

  # Wraps a hand-built AST fragment into a parsed value, the way the port
  # adapter would produce it.
  defp normalize_hand_built(ast) do
    OneShot.normalize_one_shot_query(%Parsed{text: "", ast: ast, parser: DecypherPort})
  end

  # Builds a SinglePart body fragment from clauses and a body value.
  defp single_part_ast(clauses: clauses, body: body) do
    %{
      "statements" => [
        %{
          "body" => %{
            "SingleQuery" => %{
              "kind" => %{"SinglePart" => %{"clauses" => clauses, "body" => body}}
            }
          }
        }
      ]
    }
  end

  # Builds a MATCH clause fragment with optional pattern parts, a path, and a
  # WHERE clause (omitted to exercise the missing-key path).
  defp match_clause(opts) do
    match = %{"optional" => false}

    match =
      if Keyword.has_key?(opts, :pattern_parts) do
        Map.put(match, "pattern", %{"parts" => Keyword.fetch!(opts, :pattern_parts)})
      else
        match
      end

    match =
      if Keyword.has_key?(opts, :path) do
        Map.put(match, "pattern", %{"parts" => [Keyword.fetch!(opts, :path)]})
      else
        match
      end

    %{"Reading" => %{"Match" => match}}
  end

  # Builds a path fragment whose start node is the given one.
  defp with_start(path, node), do: Map.put(path, "start", node)

  # Builds a path fragment from a start node and chains.
  defp path_with_chains(start_node, chains) do
    %{"anonymous" => %{"element" => %{"Path" => %{"start" => start_node, "chains" => chains}}}}
  end

  # Builds a named pattern node fragment.
  defp named_node(name) do
    %{
      "variable" => %{"name" => %{"name" => name}},
      "labels" => [],
      "properties" => nil,
      "where_clause" => nil
    }
  end

  # Builds a variable expression fragment.
  defp variable_ast(name), do: %{"Variable" => %{"name" => %{"name" => name}}}

  # Builds a property lookup expression fragment over a variable.
  defp property_lookup_ast(variable, key) do
    %{
      "PropertyLookup" => %{
        "base" => variable_ast(variable),
        "property" => %{"name" => %{"name" => key}}
      }
    }
  end

  # Builds a SET clause fragment over its items.
  defp set_clause(items), do: %{"Updating" => %{"Set" => %{"items" => items}}}

  # Builds $that.<key>.
  defp that_property(key),
    do: %Expression.Property{base: %Expression.Parameter{name: "that"}, key: key}

  # Builds idFrom(<prefix>, <argument>).
  defp id_from(prefix, argument),
    do: %Expression.Function{
      name: "idFrom",
      arguments: [%Expression.Literal{value: prefix}, argument]
    }

  # Builds <left> + <right>.
  defp add(left, right), do: %Expression.Binary{operator: :add, left: left, right: right}

  # Builds a RETURN item fragment over a variable expression.
  defp return_variable_item(name) do
    %{"expression" => variable_ast(name), "alias" => nil, "expression_text" => name}
  end
end
