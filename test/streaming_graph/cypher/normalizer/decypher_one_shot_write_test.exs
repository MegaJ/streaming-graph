defmodule StreamingGraph.Cypher.Normalizer.Decypher.OneShot.WriteTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.Testing.DecypherFragments

  # The three tier-0 example queries, verbatim: the two ingest queries
  # (MATCH the nodes by id, SET their properties and labels, CREATE the
  # edges between them) and the enrichment query (MATCH the path pattern,
  # CREATE the NEXT edges, project through WITH, RETURN the url).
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
      expected_steps = [
        {:anchor, "n", {:node_id, %Expression.Parameter{name: "id"}}},
        {:set_property, "n", "x", %Expression.Literal{value: 1}},
        {:project, [{nil, %Expression.Variable{name: "n"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n) WHERE id(n) = $id SET n.x = 1 RETURN n"
               )

      assert steps == expected_steps
    end

    test "lowers a label item into a set_label step" do
      expected_steps = [
        {:anchor, "n", {:node_id, %Expression.Parameter{name: "id"}}},
        {:set_label, "n", "Person"},
        {:project, [{nil, %Expression.Variable{name: "n"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n) WHERE id(n) = $id SET n:Person RETURN n"
               )

      assert steps == expected_steps
    end

    test "lowers SET items in item order" do
      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n) WHERE id(n) = $id SET n.y = 1, n:Person RETURN n"
               )

      assert [
               {:anchor, "n", {:node_id, %Expression.Parameter{name: "id"}}},
               {:set_property, "n", "y", %Expression.Literal{value: 1}},
               {:set_label, "n", "Person"},
               {:project, [_items], false}
             ] = steps
    end

    test "lowers each label of a multi-label item into its own set_label step" do
      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot("MATCH (n) WHERE id(n) = $id SET n:A:B RETURN n")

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
          "property" => DecypherFragments.property_lookup_ast("n", "x"),
          "value" => %{"Literal" => %{"Number" => %{"value" => %{"Integer" => 1}}}},
          "operator" => "Add"
        }
      }

      match = %{
        "optional" => false,
        "where_clause" => nil,
        "pattern" => %{
          "parts" => [DecypherFragments.named_node("n") |> DecypherFragments.path_with_chains([])]
        }
      }

      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.normalize_hand_built(
                 DecypherFragments.single_part_ast(
                   clauses: [
                     %{"Reading" => %{"Match" => match}},
                     DecypherFragments.set_clause([set_item])
                   ],
                   body: %{
                     "Return" => %{
                       "items" => [DecypherFragments.return_variable_item("n")],
                       "star" => false
                     }
                   }
                 )
               )

      assert message =~ "operator other than ="
    end

    test "rejects assigning a variable" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n) WHERE id(n) = $id SET n = {x: 1} RETURN n"
               )

      assert message =~ "assign a variable"
    end

    test "rejects a dynamic property key" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n) WHERE id(n) = $id SET n[$key] = 1 RETURN n"
               )

      assert message =~ "dynamic property key"
    end

    # `e.labels` is a property access on the bound `e`, so the analyzer passes
    # the query; the normalizer still rejects the dynamic label.
    test "rejects a dynamic label" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n), (e) WHERE id(n) = $id AND id(e) = $eId SET n:$(e.labels) RETURN n"
               )

      assert message =~ "static label"
    end

    test "rejects setting a property on a non-variable expression" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n) WHERE id(n) = $id SET n.a.b = 1 RETURN n"
               )

      assert message =~ "not variables"
    end
  end

  describe "CREATE clauses (rule 8)" do
    test "lowers a relationship into a create_edge step" do
      expected_steps = [
        {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
        {:anchor, "b", {:node_id, %Expression.Parameter{name: "bId"}}},
        {:create_edge, "a", "R", "b"},
        {:project, [{nil, %Expression.Variable{name: "a"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[:R]->(b)
               RETURN a
               """)

      assert steps == expected_steps
    end

    test "follows the written direction: a left arrow creates from the right node" do
      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)<-[:R]-(b)
               RETURN a
               """)

      assert {:create_edge, "b", "R", "a"} in steps
    end

    test "lowers a chain into create_edge steps in path order" do
      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot("""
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

    # The analyzer rejects this query at the public boundary — a bare CREATE
    # node whose variable the MATCH already declared is a redeclaration, which
    # is invalid Cypher — so it can only reach the normalizer through the
    # parse-and-lower helper, which skips analyze. What is pinned here is the
    # normalizer's own behavior: a bound bare node adds no steps beyond the
    # anchor the MATCH already produced. (Bound endpoints of a CREATE
    # relationship lower to their anchor plus the create_edge step, covered by
    # the tests above.)
    test "lowers a bound bare node into no steps" do
      expected_steps = [
        {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
        {:project, [{nil, %Expression.Variable{name: "a"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (a) WHERE id(a) = $aId CREATE (a) RETURN a"
               )

      assert steps == expected_steps
    end

    test "flushes the MATCH expansion before checking the CREATE endpoints" do
      expected_steps = [
        {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
        {:expand, "a", :outgoing, "R", "b"},
        {:create_edge, "a", "S", "b"},
        {:project, [{nil, %Expression.Variable{name: "a"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot("""
               MATCH (a)-[:R]->(b)
               WHERE id(a) = $aId
               CREATE (a)-[:S]->(b)
               RETURN a
               """)

      assert steps == expected_steps
    end

    test "rejects an unbound endpoint naming the constraint" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("""
               MATCH (a)
               WHERE id(a) = $aId
               CREATE (a)-[:R]->(b)
               RETURN a
               """)

      assert message =~ "unbound"
    end

    test "rejects a bare node with an unbound variable" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("CREATE (n)")

      assert message =~ "unbound"
    end

    test "rejects labels on a CREATE node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[:R]->(b:Foo)
               RETURN a
               """)

      assert message =~ "labels"
    end

    test "rejects a property map on a CREATE node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[:R]->(b {x: 1})
               RETURN a
               """)

      assert message =~ "property maps in CREATE patterns"
    end

    test "rejects a relationship variable" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[r:R]->(b)
               RETURN a
               """)

      assert message =~ "relationship variables"
    end

    test "rejects an undirected relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-[:R]-(b)
               RETURN a
               """)

      assert message =~ "relationship direction"
    end

    test "rejects an untyped relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("""
               MATCH (a), (b)
               WHERE id(a) = $aId AND id(b) = $bId
               CREATE (a)-->(b)
               RETURN a
               """)

      assert message =~ "typed relationship"
    end

    test "rejects INSERT naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("INSERT (a)-[:R]->(b)")

      assert message =~ "INSERT"
    end
  end

  describe "WITH and multi-part queries (rule 1)" do
    test "chains a multi-part query into one plan with a project step per projection" do
      expected_steps = [
        {:anchor, "n", :scan},
        {:project, [{"m", %Expression.Variable{name: "n"}}], false},
        {:project, [{nil, %Expression.Variable{name: "m"}}], false}
      ]

      assert {:ok, %Plan{steps: steps, columns: columns}} =
               DecypherFragments.lower_one_shot("MATCH (n) WITH n AS m RETURN m")

      assert steps == expected_steps

      assert columns == ["m"]
    end

    test "chains three parts into one plan" do
      expected_steps = [
        {:anchor, "n", :scan},
        {:project, [{"a", %Expression.Variable{name: "n"}}], false},
        {:anchor, "m", :scan},
        {:project,
         [{nil, %Expression.Variable{name: "a"}}, {"b", %Expression.Variable{name: "m"}}], false},
        {:project, [{nil, %Expression.Variable{name: "b"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot("""
               MATCH (n)
               WITH n AS a
               MATCH (m)
               WITH a, m AS b
               RETURN b
               """)

      assert steps == expected_steps
    end

    test "sets distinct? on the WITH project only" do
      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot("MATCH (n) WITH DISTINCT n RETURN n")

      assert [
               {:anchor, "n", :scan},
               {:project, [_items], true},
               {:project, [_return_items], false}
             ] = steps
    end

    test "lowers a WHERE attached to WITH into a filter after the project" do
      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot(~s|MATCH (n) WITH n WHERE n.x = 1 RETURN n|)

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
               DecypherFragments.lower_one_shot("MATCH (n) WITH * RETURN n")

      assert message =~ "WITH *"
    end

    test "rejects WITH written as LET naming the form" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("MATCH (n) LET n = m RETURN n")

      assert message =~ "LET"
    end

    test "rejects ORDER BY on WITH naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("MATCH (n) WITH n ORDER BY n.x RETURN n")

      assert message =~ "ORDER BY"
    end

    test "still rejects unsupported clauses after a WITH" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("MATCH (n) WITH n DELETE n RETURN n")

      assert message =~ "DELETE"
    end
  end

  # The composition without a WITH: a query with no `WITH` is one part whose
  # clauses run in source order, so a read clause may follow a write clause
  # with no intervening `WITH`. Each write clause flushes the pending MATCH
  # material first (rules 5 and 6), and a later MATCH contributes pending
  # material again; the final flush and the RETURN project close the plan.
  describe "composition without WITH (rule 1)" do
    test "lowers write-then-read without a WITH into one chained plan" do
      expected_steps = [
        {:anchor, "n", :scan},
        {:set_property, "n", "x", %Expression.Literal{value: 1}},
        {:anchor, "m", :scan},
        {:expand, "m", :outgoing, "R", "k"},
        {:project, [{nil, id_of("k")}], false}
      ]

      assert {:ok, %Plan{steps: steps, columns: columns}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n) SET n.x = 1 MATCH (m)-[:R]->(k) RETURN id(k)"
               )

      assert steps == expected_steps

      assert columns == ["id(k)"]
    end

    test "lowers two MATCH clauses without a WITH into one plan" do
      expected_steps = [
        {:anchor, "n", :scan},
        {:anchor, "m", :scan},
        {:expand, "m", :outgoing, "R", "k"},
        {:project, [{nil, id_of("k")}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot("MATCH (n) MATCH (m)-[:R]->(k) RETURN id(k)")

      assert steps == expected_steps
    end

    test "lowers read-write-read-write chains without a WITH into one plan" do
      expected_steps = [
        {:anchor, "n", :scan},
        {:set_property, "n", "x", %Expression.Literal{value: 1}},
        {:anchor, "m", :scan},
        {:expand, "m", :outgoing, "R", "k"},
        {:set_property, "k", "y", %Expression.Literal{value: 2}},
        {:project, [{nil, %Expression.Variable{name: "m"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n) SET n.x = 1 MATCH (m)-[:R]->(k) SET k.y = 2 RETURN m"
               )

      assert steps == expected_steps
    end

    test "places a later MATCH's WHERE filter after its own bindings" do
      expected_steps = [
        {:anchor, "n", :scan},
        {:set_property, "n", "x", %Expression.Literal{value: 1}},
        {:anchor, "m", :scan},
        {:filter,
         %Expression.Binary{
           operator: :eq,
           left: %Expression.Property{base: %Expression.Variable{name: "m"}, key: "b"},
           right: %Expression.Property{base: %Expression.Variable{name: "n"}, key: "x"}
         }},
        {:project, [{nil, %Expression.Variable{name: "m"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n) SET n.x = 1 MATCH (m) WHERE m.b = n.x RETURN m"
               )

      assert steps == expected_steps
    end

    test "chains a filtered, patterned MATCH into a later MATCH without a WITH" do
      # The first MATCH contributes its expand and places its WHERE filter
      # right after the step binding `event` (rule 6); the second MATCH then
      # contributes another expand from the same binding, all in one plan.
      expected_steps = [
        {:anchor, "file", :scan},
        {:expand, "file", :outgoing, "EVENT", "event"},
        {:filter,
         %Expression.Binary{
           operator: :lt,
           left: %Expression.Property{base: %Expression.Variable{name: "event"}, key: "time"},
           right: %Expression.Parameter{name: "before"}
         }},
        {:expand, "event", :outgoing, "WHO", "process"},
        {:project, [{nil, %Expression.Variable{name: "process"}}], false}
      ]

      assert {:ok, %Plan{steps: steps, columns: columns}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (file)-[:EVENT]->(event) WHERE event.time < $before " <>
                   "MATCH (event)-[:WHO]->(process) RETURN process"
               )

      assert steps == expected_steps

      assert columns == ["process"]
    end

    test "creates an edge between reads without a WITH and reads again" do
      expected_steps = [
        {:anchor, "n", :scan},
        {:anchor, "n2", :scan},
        {:set_property, "n", "x", %Expression.Literal{value: 1}},
        {:create_edge, "n", "R", "n2"},
        {:anchor, "m", :scan},
        {:project, [{nil, %Expression.Variable{name: "m"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot(
                 "MATCH (n), (n2) SET n.x = 1 CREATE (n)-[:R]->(n2) MATCH (m) RETURN m"
               )

      assert steps == expected_steps
    end

    test "keeps the WITH composition lowering with writes in its parts" do
      expected_steps = [
        {:anchor, "n", :scan},
        {:set_property, "n", "x", %Expression.Literal{value: 1}},
        {:project, [{nil, %Expression.Variable{name: "n"}}], false},
        {:anchor, "m", :scan},
        {:project, [{nil, %Expression.Variable{name: "m"}}], false}
      ]

      assert {:ok, %Plan{steps: steps}} =
               DecypherFragments.lower_one_shot("MATCH (n) SET n.x = 1 WITH n MATCH (m) RETURN m")

      assert steps == expected_steps
    end
  end

  describe "documented queries (section 10.2)" do
    test "lowers the endpoint-event ingest query to its documented plan" do
      expected_steps = [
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

      assert {:ok, %Plan{steps: steps, columns: []}} =
               DecypherFragments.lower_one_shot(@tier0_ingest_endpoint_event)

      assert steps == expected_steps
    end

    test "lowers the network-event ingest query to its documented plan" do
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

      expected_steps = [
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

      {:ok, %Plan{steps: steps, columns: []}} =
        DecypherFragments.lower_one_shot(@tier0_ingest_network_event)

      assert steps == expected_steps
    end

    test "lowers the enrichment query to its documented plan" do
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

      expected_steps = [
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

      {:ok, %Plan{steps: steps, columns: columns}} =
        DecypherFragments.lower_one_shot(@tier0_enrichment_query)

      assert steps == expected_steps

      assert columns == ["url"]
    end
  end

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

  # Builds id(<variable>).
  defp id_of(name),
    do: %Expression.Function{name: "id", arguments: [%Expression.Variable{name: name}]}
end
