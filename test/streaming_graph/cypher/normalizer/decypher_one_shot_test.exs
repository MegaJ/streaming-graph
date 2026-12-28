defmodule StreamingGraph.Cypher.Normalizer.Decypher.OneShotTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.Cypher.Normalizer.Decypher.BFS
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.Testing.DecypherFragments
  alias StreamingGraph.Testing.SweepOracle

  # The variable universe for the sweep-oracle property test.
  @variable_pool ["a", "b", "c", "d", "e"]

  describe "unsupported clause rejection" do
    test "rejects DELETE naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (n) DELETE n")

      assert message =~ "DELETE"
    end

    test "rejects MERGE naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (n) MERGE (m) RETURN n")

      assert message =~ "MERGE"
    end

    test "rejects UNWIND naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("UNWIND [1, 2] AS x RETURN x")

      assert message =~ "UNWIND"
    end

    test "rejects CALL naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               DecypherFragments.lower_one_shot("MATCH (n) CALL recentNodes(1) RETURN n")

      assert message =~ "CALL"
    end

    # recentNodes is in the default catalog, so the analyzer passes the CALL
    # through and the normalizer's own rejection is what the public boundary
    # reports.
    test "rejects a cataloged CALL through the public boundary naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (n) CALL recentNodes(1) RETURN n")

      assert message =~ "CALL"
    end

    test "rejects OPTIONAL MATCH naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (n) OPTIONAL MATCH (m) RETURN n")

      assert message =~ "OPTIONAL MATCH"
    end

    test "rejects RETURN * naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (n) RETURN *")

      assert message =~ "RETURN *"
    end

    test "rejects ORDER BY, SKIP, and LIMIT naming the constructs" do
      for {query_text, construct} <- [
            {"MATCH (n) RETURN n ORDER BY n.x", "ORDER BY"},
            {"MATCH (n) RETURN n SKIP 1", "SKIP"},
            {"MATCH (n) RETURN n LIMIT 2", "LIMIT"}
          ] do
        assert {:error, %Error{kind: :unsupported, message: message}} =
                 Cypher.parse_and_lower_one_shot_query(query_text)

        assert message =~ construct
      end
    end

    # Both sides return the same column name, so the analyzer passes the
    # query; the normalizer still rejects the UNION.
    test "rejects a UNION naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query(
                 "MATCH (n) RETURN n AS x UNION MATCH (m) RETURN m AS x"
               )

      assert message =~ "UNION"
    end
  end

  describe "supported query shape" do
    test "accepts a MATCH with WHERE and RETURN [DISTINCT] and yields a plan" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query(
                 ~s|MATCH (n) WHERE n.x = "WRITE" RETURN DISTINCT n|
               )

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
               Cypher.parse_and_lower_one_shot_query(
                 "MATCH (file) WHERE id(file) = $that.fileId RETURN file"
               )

      assert steps == [
               {:anchor, "file",
                {:node_id,
                 %Expression.Property{base: %Expression.Parameter{name: "that"}, key: "fileId"}}},
               {:project, [{nil, %Expression.Variable{name: "file"}}], false}
             ]
    end

    test "anchors a variable from an expr = id() conjunct" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query(
                 "MATCH (file) WHERE $that.fileId = id(file) RETURN file"
               )

      assert steps == [
               {:anchor, "file",
                {:node_id,
                 %Expression.Property{base: %Expression.Parameter{name: "that"}, key: "fileId"}}},
               {:project, [{nil, %Expression.Variable{name: "file"}}], false}
             ]
    end

    test "anchors several variables from several id() conjuncts" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query("""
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
               Cypher.parse_and_lower_one_shot_query("""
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
               DecypherFragments.lower_one_shot(~s|MATCH (n) WHERE m.x = "WRITE" RETURN n|)

      assert message =~ "unbound variable m"
    end
  end

  describe "scanning (rule 5 fallback)" do
    test "scans an unanchored variable in pattern order" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query(
                 ~s|MATCH (n), (m) WHERE n.x = "WRITE" RETURN n|
               )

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
               Cypher.parse_and_lower_one_shot_query("""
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
               Cypher.parse_and_lower_one_shot_query("""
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
               Cypher.parse_and_lower_one_shot_query(
                 "MATCH (n:Process) WHERE id(n) = $that.fileId RETURN n"
               )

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
               Cypher.parse_and_lower_one_shot_query(
                 ~s|MATCH (n:Process) WHERE n.x = "WRITE" RETURN n|
               )

      assert [
               {:anchor, "n", :scan},
               {:filter, %Expression.HasLabel{}},
               {:filter, %Expression.Binary{operator: :eq}},
               {:project, [{nil, %Expression.Variable{name: "n"}}], false}
             ] = steps
    end
  end

  describe "expansion (rule 5)" do
    test "lowers the enrichment query's MATCH pattern in frontier order from the anchor" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query("""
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
               {:expand, "file", :incoming, "EVENT", "delete_event"},
               {:filter, type_filter.("delete_event", "DELETE")},
               {:filter, time_filter.("read_event", "delete_event")},
               {:expand, "write_event", :incoming, "EVENT", "writer"},
               {:expand, "read_event", :incoming, "EVENT", "process"},
               {:expand, "delete_event", :incoming, "EVENT", "process"},
               {:expand, "process", :outgoing, "EVENT", "send_event"},
               {:filter, type_filter.("send_event", "SEND")},
               {:filter, time_filter.("read_event", "send_event")},
               {:expand, "send_event", :outgoing, "EVENT", "destination"},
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
               Cypher.parse_and_lower_one_shot_query("""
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

    test "lowers a self-loop edge exactly once" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query("""
               MATCH (a)-[:R]->(a)
               WHERE id(a) = $aId
               RETURN a
               """)

      assert steps == [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:expand, "a", :outgoing, "R", "a"},
               {:project, [{nil, %Expression.Variable{name: "a"}}], false}
             ]
    end

    test "scans an unreachable variable and expands from it" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query("""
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
               Cypher.parse_and_lower_one_shot_query("""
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

    # The sweep oracle (test/support/sweep_oracle.ex) is the pre-sg-eok
    # expansion lowering, kept runnable for comparison. The two algorithms
    # bind the same variables and lower every edge exactly once, though the
    # step order and which edge of a cycle expands versus checks may differ,
    # so the comparison is on what each lowers, not the order.
    property "agrees with the text-order sweep oracle on random patterns" do
      edge_generator =
        StreamData.map(
          StreamData.tuple({
            StreamData.integer(0..4),
            StreamData.integer(0..4),
            StreamData.member_of([:outgoing, :incoming]),
            StreamData.member_of(["R", "S"])
          }),
          fn {left, right, direction, edge_type} ->
            %{
              left: Enum.at(@variable_pool, left),
              right: Enum.at(@variable_pool, right),
              direction_from_left: direction,
              edge_type: edge_type
            }
          end
        )

      check all(
              edges <- StreamData.list_of(edge_generator, max_length: 8),
              pattern_variable_order <- StreamData.shuffle(@variable_pool),
              anchors <- StreamData.list_of(StreamData.member_of(@variable_pool), max_length: 5),
              max_runs: 50
            ) do
        bindings = MapSet.new(anchors)

        {:ok, %{steps: bfs_steps, bindings: bfs_bindings}} =
          BFS.drain(edges, pattern_variable_order, %{
            bindings: bindings,
            steps: Enum.map(anchors, &{:anchor, &1, {:node_id, nil}}),
            filters: []
          })

        {sweep_steps, sweep_bindings} =
          SweepOracle.lower_expansion(edges, pattern_variable_order, bindings)

        assert bfs_bindings == sweep_bindings

        assert scan_anchors(bfs_steps) == scan_anchors(sweep_steps)

        assert lowered_edge_frequencies(bfs_steps) == lowered_edge_frequencies(sweep_steps)
      end
    end
  end

  # The eager rule (sg-jmo): a binding event that completes an edge — both
  # endpoints now bound — emits that edge as an existence check immediately,
  # before the filters the same event made placeable attach and before the
  # next expand pops from the queue.
  describe "eager existence checks (rule 5)" do
    test "emits the check a binding event completed before the filter it made placeable" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query("""
               MATCH (b1)-[:EVENT]->(b2)
               WHERE id(b1) = $x AND id(b2) = $y
                 AND b2.first_name = b1.last_name
               RETURN b2
               """)

      assert [
               {:anchor, "b1", {:node_id, %Expression.Parameter{name: "x"}}},
               {:anchor, "b2", {:node_id, %Expression.Parameter{name: "y"}}},
               {:expand, "b1", :outgoing, "EVENT", "b2"},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{
                    base: %Expression.Variable{name: "b2"},
                    key: "first_name"
                  },
                  right: %Expression.Property{
                    base: %Expression.Variable{name: "b1"},
                    key: "last_name"
                  }
                }},
               {:project, [{nil, %Expression.Variable{name: "b2"}}], false}
             ] = steps
    end

    test "emits the checks one binding event completes in pattern-text order before the next expand" do
      # Level 2 dequeues (m)-[:V]->(x), whose expand binds x and completes
      # both (n)-[:X]->(x) and (o)-[:Y]->(x); those two check in text order
      # while (p)-[:W]->(w) — still waiting for its own expand — stays
      # behind them in the queue.
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query("""
               MATCH (a)-[:R]->(m), (a)-[:S]->(p), (a)-[:T]->(n), (a)-[:U]->(o),
                     (m)-[:V]->(x), (p)-[:W]->(w), (n)-[:X]->(x), (o)-[:Y]->(x)
               WHERE id(a) = $aId
               RETURN w
               """)

      assert [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:expand, "a", :outgoing, "R", "m"},
               {:expand, "a", :outgoing, "S", "p"},
               {:expand, "a", :outgoing, "T", "n"},
               {:expand, "a", :outgoing, "U", "o"},
               {:expand, "m", :outgoing, "V", "x"},
               {:expand, "n", :outgoing, "X", "x"},
               {:expand, "o", :outgoing, "Y", "x"},
               {:expand, "p", :outgoing, "W", "w"},
               {:project, [{nil, %Expression.Variable{name: "w"}}], false}
             ] = steps
    end

    test "emits a mid-search check before the filter the same binding event makes placeable" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query("""
               MATCH (a)-[:R]->(b), (a)-[:S]->(c), (b)-[:T]->(d), (c)-[:U]->(d)
               WHERE id(a) = $aId AND c.k = 1 AND d.k = 2
               RETURN d
               """)

      assert [
               {:anchor, "a", {:node_id, %Expression.Parameter{name: "aId"}}},
               {:expand, "a", :outgoing, "R", "b"},
               {:expand, "a", :outgoing, "S", "c"},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{base: %Expression.Variable{name: "c"}, key: "k"},
                  right: %Expression.Literal{value: 1}
                }},
               {:expand, "b", :outgoing, "T", "d"},
               {:expand, "c", :outgoing, "U", "d"},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{base: %Expression.Variable{name: "d"}, key: "k"},
                  right: %Expression.Literal{value: 2}
                }},
               {:project, [{nil, %Expression.Variable{name: "d"}}], false}
             ] = steps
    end
  end

  describe "expand order logging" do
    # Unique variable names scope the assertions to this query's trace: other
    # async tests lower their own queries concurrently, and their BFS lines
    # can land in the captured log too.
    test "the BFS logs one debug line per visited level, numbered from 1" do
      logged =
        ExUnit.CaptureLog.capture_log(fn ->
          Cypher.parse_and_lower_one_shot_query("""
          MATCH (alpha)-[:X]->(beta)-[:Y]->(gamma)
          WHERE id(alpha) = $id
          RETURN gamma
          """)
        end)

      assert logged =~ ~r/level 1: visiting 1 edge\(s\)[^\n]*"alpha"/
      assert logged =~ ~r/level 2: visiting 1 edge\(s\)[^\n]*"beta"/
      refute logged =~ ~r/level 3[^\n]*"gamma"/
    end

    test "a scan anchor between levels does not consume a level number" do
      logged =
        ExUnit.CaptureLog.capture_log(fn ->
          Cypher.parse_and_lower_one_shot_query("""
          MATCH (alpha)-[:X]->(beta), (gamma)-[:Y]->(delta)
          WHERE id(alpha) = $id
          RETURN beta, delta
          """)
        end)

      assert logged =~ ~r/level 1: visiting 1 edge\(s\)[^\n]*"alpha"/

      # The second component's edge visits at level 2 — a scan anchor for
      # gamma sits between the levels without consuming a number.
      assert logged =~ ~r/level 2: visiting 1 edge\(s\)[^\n]*"gamma"/
      refute logged =~ ~r/level 3[^\n]*"delta"/
    end
  end

  describe "projection (rule 9)" do
    test "lowers RETURN items into one project step with distinct?" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               Cypher.parse_and_lower_one_shot_query("""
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
               Cypher.parse_and_lower_one_shot_query(
                 "MATCH (n) WHERE id(n) = $that.fileId RETURN n"
               )

      assert [{:anchor, "n", {:node_id, _file_id}}, {:project, [_items], false}] = steps
    end

    test "names the column after the alias when present" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               Cypher.parse_and_lower_one_shot_query("""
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
               Cypher.parse_and_lower_one_shot_query(
                 "MATCH (n) WHERE id(n) = $that.fileId RETURN n"
               )

      assert columns == ["n"]
    end

    test "names an unaliased expression column after its source text" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               Cypher.parse_and_lower_one_shot_query("""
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
               Cypher.parse_and_lower_one_shot_query("""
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
               Cypher.parse_and_lower_one_shot_query("MATCH (a)-[:R]->() RETURN a")

      assert message =~ "named node variable"
    end

    test "rejects a property map in a pattern node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (n {a: 1}) RETURN n")

      assert message =~ "property maps in MATCH patterns"
    end

    test "rejects inline WHERE in a pattern node" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (n WHERE n.x = 1) RETURN n")

      assert message =~ "inline WHERE in MATCH patterns"
    end

    test "rejects a relationship variable" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (a)-[r:R]->(b) RETURN a")

      assert message =~ "relationship variables"
    end

    test "rejects a variable-length relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (a)-[:R*1..2]->(b) RETURN a")

      assert message =~ "variable-length relationships"
    end

    test "rejects a relationship property map" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (a)-[:R {x: 1}]->(b) RETURN a")

      assert message =~ "relationship property maps"
    end

    test "rejects inline WHERE on a relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (a)-[:R WHERE a.x = 1]->(b) RETURN a")

      assert message =~ "inline WHERE on relationships"
    end

    test "rejects an untyped relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (a)-->(b) RETURN a")

      assert message =~ "typed relationship"
    end

    test "rejects an undirected relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (a)-[:R]-(b) RETURN a")

      assert message =~ "relationship direction"
    end

    test "rejects a multi-type relationship" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (a)-[:A|B]->(b) RETURN a")

      assert message =~ "typed relationship"
    end
  end

  describe "filter placement of every expression kind" do
    test "places NOT, IS NULL, and parameter filters and computes their variables" do
      assert {:ok, %Plan{steps: steps}} =
               Cypher.parse_and_lower_one_shot_query("""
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
               DecypherFragments.lower_one_shot(~s|MATCH (n) WHERE n.x = 1 AND m.y = 2 RETURN n|)

      assert message =~ "unbound variable m"
    end
  end

  # The scan anchors of one step list, in emission order.
  defp scan_anchors(steps) do
    Enum.filter(steps, fn
      {:anchor, _variable, :scan} -> true
      _other -> false
    end)
  end

  # Normalizes each expand step to its unordered edge and counts the edges:
  # the two algorithms may expand a shared edge from different endpoints, and
  # a cycle's last edge may expand in one lowering and check in the other.
  defp lowered_edge_frequencies(steps) do
    steps
    |> Enum.filter(fn
      {:expand, _from, _direction, _edge_type, _to} -> true
      _other -> false
    end)
    |> Enum.frequencies_by(fn {:expand, from, _direction, edge_type, to} ->
      {Enum.sort([from, to]), edge_type}
    end)
  end
end
