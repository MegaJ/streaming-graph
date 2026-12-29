defmodule StreamingGraph.OneShot.ExecutorTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.OneShot.Executor
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("executor-test")

  @file_id NodeId.from_values(["executor-test", "file"])
  @other_id NodeId.from_values(["executor-test", "other"])

  @runs 25

  # The edges the exfiltration fixture plants, in build order; every one of
  # them is required by the enrichment-style query's pattern.
  @exfiltration_edge_names [
    :writer_to_write_event,
    :write_event_to_file,
    :read_event_to_file,
    :process_to_read_event,
    :delete_event_to_file,
    :process_to_delete_event,
    :process_to_send_event,
    :send_event_to_destination
  ]

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  describe "anchoring" do
    test "an anchor binds the variable to the id expression's node id" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert Executor.run(@graph_id, plan, %{"fileId" => @file_id}) ==
               {:ok, [%{"file" => @file_id}]}
    end

    test "an anchor accepts a string-form node id" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert Executor.run(@graph_id, plan, %{"fileId" => NodeId.to_string(@file_id)}) ==
               {:ok, [%{"file" => @file_id}]}
    end

    test "an anchor whose expression is not a node id fails as a semantic error" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error, %Error{kind: :semantic, message: message} = error} =
               Executor.run(@graph_id, plan, %{"fileId" => 5})

      assert message =~ "node id"
      assert error.details.reason == {:not_a_node_id, 5}
    end

    test "an anchor whose string id does not parse fails as a semantic error" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error, %Error{kind: :semantic, details: %{reason: {:not_a_node_id, "not-an-id"}}}} =
               Executor.run(@graph_id, plan, %{"fileId" => "not-an-id"})
    end

    test "anchors on different variables accumulate into one binding" do
      plan =
        plan_with_columns(
          [
            {:anchor, "source", {:node_id, parameter("sourceId")}},
            {:anchor, "destination", {:node_id, parameter("destinationId")}},
            {:project, [{nil, variable("source")}, {nil, variable("destination")}], false}
          ],
          ["source", "destination"]
        )

      assert Executor.run(@graph_id, plan, %{"sourceId" => @file_id, "destinationId" => @other_id}) ==
               {:ok, [%{"source" => @file_id, "destination" => @other_id}]}
    end

    test "a missing parameter fails as a semantic error" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error,
              %Error{
                kind: :semantic,
                details: %{reason: {:missing_parameter, "fileId"}}
              }} = Executor.run(@graph_id, plan, %{})
    end
  end

  describe "projection" do
    test "an intermediate project renames a variable for later steps" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:project, [{"x", variable("n")}], false},
            {:project, [{nil, variable("x")}], false}
          ],
          ["x"]
        )

      assert Executor.run(@graph_id, plan, %{"nId" => @file_id}) == {:ok, [%{"x" => @file_id}]}
    end

    test "an intermediate project item without an alias must be a bare variable" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:project, [{nil, property_on("n", "kind")}], false},
            {:project, [{nil, variable("n")}], false}
          ],
          ["n"]
        )

      assert {:error, %Error{kind: :unsupported, message: message}} =
               Executor.run(@graph_id, plan, %{"nId" => @file_id})

      assert message =~ "bare variable"
    end

    # TODO(#167): this plan is hand-built; a lowering of an analyzer-valid
    # query should be asserted to produce these steps. The sweep over the
    # hand-crafted plans in this file is tracked in #167.
    test "an intermediate bare-variable project item names its column with the variable" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:project, [{nil, variable("n")}], false},
            {:project, [{nil, variable("n")}], false}
          ],
          ["n"]
        )

      assert Executor.run(@graph_id, plan, %{"nId" => @file_id}) == {:ok, [%{"n" => @file_id}]}
    end
  end

  describe "executing create_edge steps" do
    test "a create_edge step adds both half-edges and leaves bindings unchanged" do
      plan =
        plan_with_columns(
          [
            {:anchor, "source", {:node_id, parameter("sourceId")}},
            {:anchor, "target", {:node_id, parameter("targetId")}},
            {:create_edge, "source", "EVENT", "target"},
            {:project, [{nil, variable("source")}, {nil, variable("target")}], false}
          ],
          ["source", "target"]
        )

      assert {:ok, [%{"source" => @file_id, "target" => @other_id}]} =
               Executor.run(@graph_id, plan, %{"sourceId" => @file_id, "targetId" => @other_id})

      assert MapSet.to_list(NodeRouter.get_node_snapshot(@graph_id, @file_id).half_edges) ==
               [{:outgoing, "EVENT", @other_id}]

      assert MapSet.to_list(NodeRouter.get_node_snapshot(@graph_id, @other_id).half_edges) ==
               [{:incoming, "EVENT", @file_id}]
    end

    test "an expansion after a create_edge step observes the edge the query created" do
      # The Cypher-5 form of "create an edge between two anchored nodes, then
      # project the other end": the write part and the read part are separate
      # parts split by WITH, so the read observes the write. The lowering is
      # the anchor pair, the create_edge, the WITH's project, and the read
      # part's expand and project.
      query = """
      MATCH (source), (target)
      WHERE id(source) = $sourceId AND id(target) = $targetId
      CREATE (source)-[:EVENT]->(target)
      WITH source
      MATCH (source)-[:EVENT]->(found)
      RETURN found
      """

      assert {:ok, plan} = Cypher.parse_and_lower_one_shot_query(query)

      assert plan.steps ==
               [
                 {:anchor, "source", {:node_id, parameter("sourceId")}},
                 {:anchor, "target", {:node_id, parameter("targetId")}},
                 {:create_edge, "source", "EVENT", "target"},
                 {:project, [{nil, variable("source")}], false},
                 {:expand, "source", :outgoing, "EVENT", "found"},
                 {:project, [{nil, variable("found")}], false}
               ]

      # The expansion reads the source's snapshot after the create applied, so
      # it discovers the edge this query created and projects the other end.
      assert {:ok, [%{"found" => @other_id}]} =
               Executor.run(@graph_id, plan, %{"sourceId" => @file_id, "targetId" => @other_id})

      assert MapSet.to_list(NodeRouter.get_node_snapshot(@graph_id, @file_id).half_edges) ==
               [{:outgoing, "EVENT", @other_id}]

      assert MapSet.to_list(NodeRouter.get_node_snapshot(@graph_id, @other_id).half_edges) ==
               [{:incoming, "EVENT", @file_id}]
    end

    test "one edge per binding" do
      left = NodeId.from_values(["executor-test", "edge-left"])
      right = NodeId.from_values(["executor-test", "edge-right"])
      create_event_edge(@graph_id, @file_id, left)
      create_event_edge(@graph_id, @file_id, right)
      Testing.wait_for_quiescence(@graph_id)

      # The expand binds `n` once per existing neighbor, so the create_edge
      # step runs once per binding and adds one LINK edge per neighbor.
      plan =
        plan_with_columns(
          [
            {:anchor, "from", {:node_id, parameter("fromId")}},
            {:expand, "from", :outgoing, "EVENT", "n"},
            {:create_edge, "from", "LINK", "n"}
          ],
          []
        )

      assert {:ok, []} = Executor.run(@graph_id, plan, %{"fromId" => @file_id})

      assert MapSet.member?(
               NodeRouter.get_node_snapshot(@graph_id, left).half_edges,
               {:incoming, "LINK", @file_id}
             )

      assert MapSet.member?(
               NodeRouter.get_node_snapshot(@graph_id, right).half_edges,
               {:incoming, "LINK", @file_id}
             )
    end

    test "a create_edge naming an unbound variable fails the query without creating" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:create_edge, "ghost", "EVENT", "n"}
          ],
          []
        )

      assert {:error,
              %Error{
                kind: :semantic,
                details: %{reason: {:unbound_variable, "ghost"}}
              }} = Executor.run(@graph_id, plan, %{"nId" => @file_id})

      assert MapSet.to_list(NodeRouter.get_node_snapshot(@graph_id, @file_id).half_edges) == []
    end

    test "an expansion later in the same query sees the edge the query created" do
      plan =
        plan_with_columns(
          [
            {:anchor, "source", {:node_id, parameter("sourceId")}},
            {:anchor, "target", {:node_id, parameter("targetId")}},
            {:create_edge, "source", "EVENT", "target"},
            {:expand, "source", :outgoing, "EVENT", "found"},
            {:project, [{nil, variable("found")}], false}
          ],
          ["found"]
        )

      # The expansion reads the source's snapshot after the create applied, so
      # it discovers the edge this query created and projects the other end.
      assert {:ok, [%{"found" => @other_id}]} =
               Executor.run(@graph_id, plan, %{"sourceId" => @file_id, "targetId" => @other_id})

      assert MapSet.to_list(NodeRouter.get_node_snapshot(@graph_id, @file_id).half_edges) ==
               [{:outgoing, "EVENT", @other_id}]
    end
  end

  describe "executing write steps" do
    test "a set_property step writes the evaluated value to the bound node" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:set_property, "n", "kind", literal("file")},
            {:project, [{nil, variable("n")}], false}
          ],
          ["n"]
        )

      assert {:ok, [%{"n" => @file_id}]} = Executor.run(@graph_id, plan, %{"nId" => @file_id})
      assert NodeRouter.get_node_snapshot(@graph_id, @file_id).properties == %{"kind" => "file"}
    end

    test "a set_label step adds the label to the bound node" do
      plan =
        plan_with_columns(
          [{:anchor, "n", {:node_id, parameter("nId")}}, {:set_label, "n", "Process"}],
          []
        )

      assert {:ok, []} = Executor.run(@graph_id, plan, %{"nId" => @file_id})

      assert MapSet.to_list(NodeRouter.get_node_snapshot(@graph_id, @file_id).labels) == [
               "Process"
             ]
    end

    test "a read later in the same query sees the query's own write" do
      :ok =
        NodeRouter.apply_write_operations(@graph_id, @file_id, [{:set_property, "kind", "old"}])

      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:set_property, "n", "kind", literal("new")},
            {:project, [{nil, property_on("n", "kind")}], false}
          ],
          ["n.kind"]
        )

      # The projection reads the node through the per-query snapshot cache,
      # which the write refreshed, so it observes the value the query set —
      # matching the Cypher rule that a clause observes every write done by
      # the clauses before it.
      assert {:ok, [%{"n.kind" => "new"}]} = Executor.run(@graph_id, plan, %{"nId" => @file_id})
      assert NodeRouter.get_node_snapshot(@graph_id, @file_id).properties["kind"] == "new"
    end

    test "a write expression is evaluated per binding" do
      left = NodeId.from_values(["executor-test", "left"])
      right = NodeId.from_values(["executor-test", "right"])
      :ok = NodeRouter.apply_write_operations(@graph_id, left, [{:set_property, "seed", 1}])
      :ok = NodeRouter.apply_write_operations(@graph_id, right, [{:set_property, "seed", 2}])
      create_event_edge(@graph_id, @file_id, left)
      create_event_edge(@graph_id, @file_id, right)
      Testing.wait_for_quiescence(@graph_id)

      # The expand binds `n` once per seeded neighbor, so the write expression
      # must evaluate once per binding: each node copies its own seed.
      plan =
        plan_with_columns(
          [
            {:anchor, "from", {:node_id, parameter("fromId")}},
            {:expand, "from", :outgoing, "EVENT", "n"},
            {:set_property, "n", "copy", property_on("n", "seed")}
          ],
          []
        )

      assert {:ok, []} = Executor.run(@graph_id, plan, %{"fromId" => @file_id})

      assert NodeRouter.get_node_snapshot(@graph_id, left).properties == %{
               "seed" => 1,
               "copy" => 1
             }

      assert NodeRouter.get_node_snapshot(@graph_id, right).properties == %{
               "seed" => 2,
               "copy" => 2
             }
    end

    test "a write step naming an unbound variable fails the query without writing" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:set_property, "ghost", "kind", literal("file")}
          ],
          []
        )

      assert {:error,
              %Error{
                kind: :semantic,
                details: %{reason: {:unbound_variable, "ghost"}}
              }} = Executor.run(@graph_id, plan, %{"nId" => @file_id})

      assert NodeRouter.get_node_snapshot(@graph_id, @file_id).properties == %{}
    end
  end

  describe "plans without a projection" do
    test "a plan whose final step is not a project yields no rows" do
      plan = %Plan{steps: [{:anchor, "file", {:node_id, parameter("fileId")}}], columns: []}

      assert Executor.run(@graph_id, plan, %{"fileId" => @file_id}) == {:ok, []}
    end
  end

  describe "semantic error messages" do
    test "an unknown function names the function in the message" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:filter, %Expression.Function{name: "nope", arguments: []}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error, %Error{kind: :semantic, message: message} = error} =
               Executor.run(@graph_id, plan, %{"fileId" => @file_id})

      assert message =~ "unknown function nope"
      assert error.details.reason == {:unknown_function, "nope"}
    end

    test "an invalid function argument carries the function's message" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:filter, %Expression.Function{name: "id", arguments: [literal(5)]}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error, %Error{kind: :semantic, message: message} = error} =
               Executor.run(@graph_id, plan, %{"fileId" => @file_id})

      assert message =~ "id expects a node reference"
      assert error.details.reason == {:invalid_argument, "id expects a node reference"}
    end

    test "property access on a value without properties fails as a semantic error" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:filter, %Expression.Property{base: literal(5), key: "kind"}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error, %Error{kind: :semantic, message: message} = error} =
               Executor.run(@graph_id, plan, %{"fileId" => @file_id})

      assert message =~ "property access"

      assert error.details.reason ==
               {:invalid_property_access, "property access on a value without properties"}
    end
  end

  describe "expanding" do
    test "an expand discovers one binding per matching half-edge" do
      event_a = NodeId.from_values(["executor-test", "event-a"])
      event_b = NodeId.from_values(["executor-test", "event-b"])

      create_event_edge(@graph_id, event_a, @file_id)
      create_event_edge(@graph_id, event_b, @file_id)
      Testing.wait_for_quiescence(@graph_id)

      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:expand, "file", :incoming, "EVENT", "event"},
            {:project, [{nil, variable("event")}], false}
          ],
          ["event"]
        )

      assert {:ok, rows} = Executor.run(@graph_id, plan, %{"fileId" => @file_id})

      assert MapSet.new(rows) == MapSet.new([%{"event" => event_a}, %{"event" => event_b}])
    end

    test "an expand follows outgoing half-edges from the from-variable's point of view" do
      create_event_edge(@graph_id, @file_id, @other_id)
      Testing.wait_for_quiescence(@graph_id)

      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:expand, "file", :outgoing, "EVENT", "other"},
            {:project, [{nil, variable("other")}], false}
          ],
          ["other"]
        )

      assert Executor.run(@graph_id, plan, %{"fileId" => @file_id}) ==
               {:ok, [%{"other" => @other_id}]}
    end

    test "an expand with both endpoints bound keeps the binding when the half-edge exists" do
      event = NodeId.from_values(["executor-test", "event"])
      create_event_edge(@graph_id, event, @file_id)
      Testing.wait_for_quiescence(@graph_id)

      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:anchor, "event", {:node_id, parameter("eventId")}},
            {:expand, "file", :incoming, "EVENT", "event"},
            {:project, [{nil, variable("event")}], false}
          ],
          ["event"]
        )

      assert Executor.run(@graph_id, plan, %{"fileId" => @file_id, "eventId" => event}) ==
               {:ok, [%{"event" => event}]}
    end

    test "an expand with both endpoints bound drops the binding when the half-edge is missing" do
      process = NodeId.from_values(["executor-test", "process"])

      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:anchor, "process", {:node_id, parameter("processId")}},
            {:expand, "file", :incoming, "EVENT", "process"},
            {:project, [{nil, variable("process")}], false}
          ],
          ["process"]
        )

      assert Executor.run(@graph_id, plan, %{"fileId" => @file_id, "processId" => process}) ==
               {:ok, []}
    end

    test "an expand along half-edges the from-node does not have yields no bindings" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:expand, "file", :incoming, "EVENT", "event"},
            {:project, [{nil, variable("event")}], false}
          ],
          ["event"]
        )

      assert Executor.run(@graph_id, plan, %{"fileId" => @file_id}) == {:ok, []}
    end

    test "an expand from an unbound variable fails as a semantic error" do
      plan =
        plan_with_columns(
          [
            {:expand, "ghost", :outgoing, "EVENT", "x"},
            {:project, [{nil, variable("x")}], false}
          ],
          ["x"]
        )

      assert {:error, %Error{kind: :semantic, message: message} = error} =
               Executor.run(@graph_id, plan, %{})

      assert message =~ "unbound variable ghost"
      assert error.details.reason == {:unbound_variable, "ghost"}
    end
  end

  describe "filtering" do
    test "a filter keeps the bindings whose expression is true" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:filter, binary(:eq, parameter("kind"), literal("file"))},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert Executor.run(@graph_id, plan, %{"fileId" => @file_id, "kind" => "file"}) ==
               {:ok, [%{"file" => @file_id}]}
    end

    test "a filter drops the bindings whose expression is false, leaving no survivors" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:filter, binary(:eq, parameter("kind"), literal("other"))},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert Executor.run(@graph_id, plan, %{"fileId" => @file_id, "kind" => "file"}) == {:ok, []}
    end

    test "a filter drops the bindings whose expression is unknown (null)" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:filter, binary(:eq, literal(1), literal("a"))},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert Executor.run(@graph_id, plan, %{"fileId" => @file_id}) == {:ok, []}
    end

    test "a filter whose evaluation fails fails the query as a semantic error" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:filter, binary(:eq, parameter("missing"), literal("x"))},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error,
              %Error{
                kind: :semantic,
                details: %{reason: {:missing_parameter, "missing"}}
              }} = Executor.run(@graph_id, plan, %{"fileId" => @file_id})
    end

    test "a HasLabel filter reads the bound node's labels" do
      labeled = NodeId.from_values(["executor-test", "labeled"])
      :ok = NodeRouter.apply_write_operations(@graph_id, labeled, [{:add_label, "Process"}])

      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:filter, %Expression.HasLabel{variable: "n", label: "Process"}},
            {:project, [{nil, variable("n")}], false}
          ],
          ["n"]
        )

      assert Executor.run(@graph_id, plan, %{"nId" => labeled}) == {:ok, [%{"n" => labeled}]}

      unlabeled_plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:filter, %Expression.HasLabel{variable: "n", label: "Endpoint"}},
            {:project, [{nil, variable("n")}], false}
          ],
          ["n"]
        )

      assert Executor.run(@graph_id, unlabeled_plan, %{"nId" => labeled}) == {:ok, []}
    end
  end

  describe "scanning" do
    test "a scan binds every live node id" do
      NodeRouter.get_node_snapshot(@graph_id, @file_id)
      NodeRouter.get_node_snapshot(@graph_id, @other_id)

      plan =
        plan_with_columns(
          [
            {:anchor, "n", :scan},
            {:project, [{nil, variable("n")}], false}
          ],
          ["n"]
        )

      assert {:ok, rows} = Executor.run(@graph_id, plan, %{})

      assert MapSet.new(rows) == MapSet.new([%{"n" => @file_id}, %{"n" => @other_id}])
    end

    test "a scan extends the bindings it receives instead of replacing them" do
      NodeRouter.get_node_snapshot(@graph_id, @file_id)
      NodeRouter.get_node_snapshot(@graph_id, @other_id)

      plan =
        plan_with_columns(
          [
            {:anchor, "a", {:node_id, parameter("aId")}},
            {:anchor, "b", :scan},
            {:project, [{nil, variable("a")}, {nil, variable("b")}], false}
          ],
          ["a", "b"]
        )

      assert {:ok, rows} = Executor.run(@graph_id, plan, %{"aId" => @file_id})

      assert MapSet.new(rows) ==
               MapSet.new([
                 %{"a" => @file_id, "b" => @file_id},
                 %{"a" => @file_id, "b" => @other_id}
               ])
    end

    test "an executed scan logs one warning" do
      NodeRouter.get_node_snapshot(@graph_id, @file_id)

      plan =
        plan_with_columns(
          [
            {:anchor, "n", :scan},
            {:project, [{nil, variable("n")}], false}
          ],
          ["n"]
        )

      logged =
        capture_log(fn ->
          assert {:ok, [%{"n" => @file_id}]} = Executor.run(@graph_id, plan, %{})
        end)

      assert logged =~ "scan"
    end

    test "a scan whose earlier steps left no bindings does not run or warn" do
      plan =
        plan_with_columns(
          [
            {:anchor, "a", {:node_id, parameter("aId")}},
            {:filter, binary(:eq, literal(1), literal("a"))},
            {:anchor, "b", :scan},
            {:project, [{nil, variable("b")}], false}
          ],
          ["b"]
        )

      logged =
        capture_log(fn ->
          assert Executor.run(@graph_id, plan, %{"aId" => @file_id}) == {:ok, []}
        end)

      assert logged == ""
    end
  end

  describe "snapshot cache" do
    test "a node read twice in one query is fetched from NodeRouter once" do
      event = NodeId.from_values(["executor-test", "cached-event"])
      :ok = NodeRouter.apply_write_operations(@graph_id, @file_id, [{:add_label, "File"}])
      create_event_edge(@graph_id, event, @file_id)
      Testing.wait_for_quiescence(@graph_id)

      # The expand reads the file's snapshot, then the HasLabel filter reads it
      # again; the per-query cache must fetch it from the node only once.
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:expand, "file", :incoming, "EVENT", "event"},
            {:filter, %Expression.HasLabel{variable: "file", label: "File"}},
            {:project, [{nil, variable("event")}], false}
          ],
          ["event"]
        )

      assert {{:ok, [%{"event" => ^event}]}, [_call]} =
               run_traced(plan, %{"fileId" => @file_id}, {NodeRouter, :get_node_snapshot, 2})
    end
  end

  describe "write batching" do
    test "consecutive write steps for one node merge into a single write batch" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:set_property, "n", "a", literal(1)},
            {:set_property, "n", "b", literal(2)},
            {:set_label, "n", "Process"},
            {:set_label, "n", "File"}
          ],
          []
        )

      assert {{:ok, []}, calls} =
               run_traced(plan, %{"nId" => @file_id}, {NodeRouter, :apply_write_operations, 3})

      assert calls == [
               [
                 @graph_id,
                 @file_id,
                 [
                   {:set_property, "a", 1},
                   {:set_property, "b", 2},
                   {:add_label, "Process"},
                   {:add_label, "File"}
                 ]
               ]
             ]
    end

    test "one write batch per node: operations are grouped by node id" do
      left = NodeId.from_values(["executor-test", "batch-left"])
      right = NodeId.from_values(["executor-test", "batch-right"])
      :ok = NodeRouter.apply_write_operations(@graph_id, left, [{:set_property, "seed", 1}])
      :ok = NodeRouter.apply_write_operations(@graph_id, right, [{:set_property, "seed", 2}])
      create_event_edge(@graph_id, @file_id, left)
      create_event_edge(@graph_id, @file_id, right)
      Testing.wait_for_quiescence(@graph_id)

      plan =
        plan_with_columns(
          [
            {:anchor, "from", {:node_id, parameter("fromId")}},
            {:expand, "from", :outgoing, "EVENT", "n"},
            {:set_property, "n", "copy", property_on("n", "seed")}
          ],
          []
        )

      assert {{:ok, []}, calls} =
               run_traced(plan, %{"fromId" => @file_id}, {NodeRouter, :apply_write_operations, 3})

      assert MapSet.new(calls) ==
               MapSet.new([
                 [@graph_id, left, [{:set_property, "copy", 1}]],
                 [@graph_id, right, [{:set_property, "copy", 2}]]
               ])
    end

    test "write steps separated by a non-write step stay in separate batches" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:set_property, "n", "a", literal(1)},
            {:filter, binary(:eq, literal(1), literal(1))},
            {:set_property, "n", "b", literal(2)}
          ],
          []
        )

      assert {{:ok, []}, calls} =
               run_traced(plan, %{"nId" => @file_id}, {NodeRouter, :apply_write_operations, 3})

      assert calls == [
               [@graph_id, @file_id, [{:set_property, "a", 1}]],
               [@graph_id, @file_id, [{:set_property, "b", 2}]]
             ]
    end
  end

  describe "distinct projection" do
    test "DISTINCT removes duplicate rows" do
      event_a = NodeId.from_values(["executor-test", "distinct-a"])
      event_b = NodeId.from_values(["executor-test", "distinct-b"])

      :ok =
        NodeRouter.apply_write_operations(@graph_id, @file_id, [{:set_property, "kind", "doc"}])

      create_event_edge(@graph_id, event_a, @file_id)
      create_event_edge(@graph_id, event_b, @file_id)
      Testing.wait_for_quiescence(@graph_id)

      expand = [
        {:anchor, "file", {:node_id, parameter("fileId")}},
        {:expand, "file", :incoming, "EVENT", "event"}
      ]

      distinct_plan =
        plan_with_columns(
          expand ++ [{:project, [{nil, property_on("file", "kind")}], true}],
          ["file.kind"]
        )

      assert Executor.run(@graph_id, distinct_plan, %{"fileId" => @file_id}) ==
               {:ok, [%{"file.kind" => "doc"}]}

      plain_plan =
        plan_with_columns(
          expand ++ [{:project, [{nil, property_on("file", "kind")}], false}],
          ["file.kind"]
        )

      assert Executor.run(@graph_id, plain_plan, %{"fileId" => @file_id}) ==
               {:ok, [%{"file.kind" => "doc"}, %{"file.kind" => "doc"}]}
    end
  end

  describe "the enrichment-style pattern end to end" do
    @enrichment_style_query ~s"""
    MATCH (writer)-[:EVENT]->(write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event)<-[:EVENT]-(process),
          (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)-[:EVENT]->(destination)
    WHERE id(file) = $that.fileId
      AND write_event.type = "WRITE" AND read_event.type = "READ"
      AND delete_event.type = "DELETE" AND send_event.type = "SEND"
      AND write_event.time < read_event.time
      AND read_event.time < delete_event.time
      AND read_event.time < send_event.time
    RETURN id(file)
    """

    test "a process without the EVENT half-edge to delete_event produces no match" do
      build_exfiltration_graph(@graph_id, omit_edge: :process_to_delete_event)

      assert StreamingGraph.run_query(@graph_id, @enrichment_style_query, %{
               "that" => %{"fileId" => @file_id}
             }) ==
               {:ok, []}
    end

    test "the full chain matches exactly once" do
      build_exfiltration_graph(@graph_id, omit_edge: nil)

      assert StreamingGraph.run_query(@graph_id, @enrichment_style_query, %{
               "that" => %{"fileId" => @file_id}
             }) ==
               {:ok, [%{"id(file)" => @file_id}]}
    end

    # The MATCH pattern requires every fixture edge, and all of its variables
    # join into one component through shared variables, so removing any single
    # edge leaves no binding that can satisfy the pattern.
    property "omitting any one fixture edge leaves no match" do
      check all(
              omitted_edge <- StreamData.member_of(@exfiltration_edge_names),
              max_runs: @runs
            ) do
        # Edges cannot be removed once created, so each generated case starts
        # from a fresh private graph; an edge kept by an earlier case would
        # otherwise survive into this one and complete the pattern.
        case_graph_id = PrivateGraph.unique_id("executor-test-property")
        :ok = PrivateGraph.start!(case_graph_id)
        build_exfiltration_graph(case_graph_id, omit_edge: omitted_edge)

        assert StreamingGraph.run_query(case_graph_id, @enrichment_style_query, %{
                 "that" => %{"fileId" => @file_id}
               }) ==
                 {:ok, []}
      end
    end
  end

  describe "acceptance against a hand-written graph" do
    test "a scan query warns and returns every live node" do
      NodeRouter.get_node_snapshot(@graph_id, @file_id)
      NodeRouter.get_node_snapshot(@graph_id, @other_id)

      logged =
        capture_log(fn ->
          assert {:ok, rows} =
                   StreamingGraph.run_query(@graph_id, ~s|MATCH (n) RETURN DISTINCT id(n) AS id|)

          assert MapSet.new(rows) ==
                   MapSet.new([%{"id" => @file_id}, %{"id" => @other_id}])
        end)

      assert logged =~ "scan"
    end

    test "a property filter returns the expected rows" do
      :ok =
        NodeRouter.apply_write_operations(@graph_id, @file_id, [{:set_property, "type", "WRITE"}])

      :ok =
        NodeRouter.apply_write_operations(@graph_id, @other_id, [{:set_property, "type", "READ"}])

      assert StreamingGraph.run_query(@graph_id, ~s|MATCH (n) WHERE n.type = "WRITE" RETURN n|) ==
               {:ok, [%{"n" => @file_id}]}
    end

    # The WITH-free form of Quine's slow-ingest example
    # (https://quine.io/learn/troubleshooting/ingest/#slow-ingests): one pattern
    # node is anchored from the payload's id, the other has no anchor, so it is
    # bound by a scan over the live nodes and narrowed by a property filter.
    @slow_ingest_query ~s"""
    MATCH (order), (customer)
    WHERE id(order) = idFrom($that.orderId)
          AND customer.name = $that.forName
    RETURN id(order)
    """

    test "the slow-ingest query anchors one node and scans the other" do
      # The lowered plan pins the slow-ingest shape: an anchor computed from
      # the payload, then a scan for the unanchored node, then its name filter.
      assert {:ok, %Plan{steps: steps, columns: ["id(order)"]}} =
               Cypher.parse_and_lower_one_shot_query(@slow_ingest_query, [])

      assert [
               {:anchor, "order",
                {:node_id,
                 %Expression.Function{
                   name: "idFrom",
                   arguments: [
                     %Expression.Property{
                       base: %Expression.Parameter{name: "that"},
                       key: "orderId"
                     }
                   ]
                 }}},
               {:anchor, "customer", :scan},
               {:filter,
                %Expression.Binary{
                  operator: :eq,
                  left: %Expression.Property{
                    base: %Expression.Variable{name: "customer"},
                    key: "name"
                  },
                  right: %Expression.Property{
                    base: %Expression.Parameter{name: "that"},
                    key: "forName"
                  }
                }},
               {:project,
                [
                  {nil,
                   %Expression.Function{
                     name: "id",
                     arguments: [%Expression.Variable{name: "order"}]
                   }}
                ], false}
             ] = steps

      # The order's id is computed from the payload, so the query answers even
      # though only the customers are live nodes; the scan binds every live
      # node id to customer and the name filter keeps the one the payload names.
      order_id = NodeId.from_values(["order-42"])
      NodeRouter.get_node_snapshot(@graph_id, order_id)

      :ok =
        NodeRouter.apply_write_operations(@graph_id, @file_id, [{:set_property, "name", "Jenny"}])

      :ok =
        NodeRouter.apply_write_operations(@graph_id, @other_id, [
          {:set_property, "name", "Amanda"}
        ])

      logged =
        capture_log(fn ->
          assert {:ok, [%{"id(order)" => ^order_id}]} =
                   StreamingGraph.run_query(@graph_id, @slow_ingest_query, %{
                     "that" => %{"orderId" => "order-42", "forName" => "Jenny"}
                   })
        end)

      assert logged =~ "scan"
    end
  end

  # Builds the exfiltration fixture around @file_id: a planted
  # write/read/delete/send chain. `omit_edge` names the one edge to leave out
  # (or nil to build the full chain); no binding can complete the pattern with
  # any of these edges missing.
  defp build_exfiltration_graph(graph_id, omit_edge: omit_edge) do
    writer = NodeId.from_values(["executor-test", "writer"])
    write_event = NodeId.from_values(["executor-test", "write-event"])
    read_event = NodeId.from_values(["executor-test", "read-event"])
    process = NodeId.from_values(["executor-test", "process"])
    delete_event = NodeId.from_values(["executor-test", "delete-event"])
    send_event = NodeId.from_values(["executor-test", "send-event"])
    destination = NodeId.from_values(["executor-test", "destination"])

    :ok =
      NodeRouter.apply_write_operations(graph_id, write_event, [
        {:set_property, "type", "WRITE"},
        {:set_property, "time", 10}
      ])

    :ok =
      NodeRouter.apply_write_operations(graph_id, read_event, [
        {:set_property, "type", "READ"},
        {:set_property, "time", 20}
      ])

    :ok =
      NodeRouter.apply_write_operations(graph_id, delete_event, [
        {:set_property, "type", "DELETE"},
        {:set_property, "time", 30}
      ])

    :ok =
      NodeRouter.apply_write_operations(graph_id, send_event, [
        {:set_property, "type", "SEND"},
        {:set_property, "time", 40}
      ])

    edge_pairs = [
      {writer, write_event},
      {write_event, @file_id},
      {read_event, @file_id},
      {process, read_event},
      {delete_event, @file_id},
      {process, delete_event},
      {process, send_event},
      {send_event, destination}
    ]

    @exfiltration_edge_names
    |> Enum.zip(edge_pairs)
    |> Enum.each(fn
      {^omit_edge, _pair} -> :omitted
      {_name, {source_id, target_id}} -> create_event_edge(graph_id, source_id, target_id)
    end)

    Testing.wait_for_quiescence(graph_id)
    :ok
  end

  # Runs the plan in a spawned process traced for calls to `mfa`, returning
  # the run's result and, in call order, the argument list of every traced
  # call, so tests can count and inspect the NodeRouter traffic one run made.
  # The module is loaded explicitly and the pattern's match count asserted,
  # because trace_pattern silently matches nothing for a module that is not
  # yet loaded (code loading is lazy), which would make the run report no
  # calls. After the run, trace_delivered/1 waits until every trace message
  # the runner generated up to sending {:ran, _} has reached this process —
  # without that barrier, a drain of the mailbox could race a trace message
  # still in flight and miss it.
  defp run_traced(plan, parameters, mfa) do
    {:module, _} = Code.ensure_loaded(elem(mfa, 0))
    1 = :erlang.trace_pattern(mfa, [], [:local])

    parent = self()

    runner =
      spawn(fn ->
        receive do
          {:run, plan, parameters} ->
            send(parent, {:ran, Executor.run(@graph_id, plan, parameters)})

            receive do
              :stop -> :stopped
            after
              1_000 -> :stopped
            end
        after
          1_000 -> :stopped
        end
      end)

    :erlang.trace(runner, true, [:call, {:tracer, parent}])
    send(runner, {:run, plan, parameters})

    assert_receive({:ran, result}, 1_000)

    :erlang.trace(runner, false, [:all])
    send(runner, :stop)
    trace_ref = :erlang.trace_delivered(runner)
    assert_receive({:trace_delivered, ^runner, ^trace_ref}, 1_000)
    calls = collected_calls(mfa, [])
    :erlang.trace_pattern(mfa, false, [:local])

    {result, calls}
  end

  # Collects the traced calls still in the mailbox. The trace pattern targets
  # exactly one MFA, so every reported call carries that function's argument
  # list.
  defp collected_calls(mfa, calls) do
    {module, function, _arity} = mfa

    receive do
      {:trace, _traced_pid, :call, {^module, ^function, arguments}} ->
        collected_calls(mfa, calls ++ [arguments])
    after
      0 -> calls
    end
  end

  describe "run_query" do
    test "runs a lowered query against the graph and returns its rows" do
      :ok = NodeRouter.apply_write_operations(@graph_id, @file_id, [{:add_label, "Process"}])

      query = ~s|MATCH (n:Process) WHERE id(n) = $id RETURN n|

      assert StreamingGraph.run_query(@graph_id, query, %{"id" => @file_id}) ==
               {:ok, [%{"n" => @file_id}]}
    end

    test "surfaces a parse error" do
      assert {:error, %Error{kind: :syntax}} = StreamingGraph.run_query(@graph_id, "MATCH (")
    end

    test "surfaces an unsupported construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               StreamingGraph.run_query(@graph_id, "MATCH (n) DELETE n")

      assert message =~ "DELETE"
    end

    # A SET query now executes its write steps through run_query/4: the graph
    # holds the written property and label after the query returns.
    test "a SET query through run_query/4 writes to the graph" do
      assert {:ok, []} =
               StreamingGraph.run_query(
                 @graph_id,
                 ~s|MATCH (n) WHERE id(n) = $id SET n.kind = "file", n:Process|,
                 %{"id" => @file_id}
               )

      snapshot = NodeRouter.get_node_snapshot(@graph_id, @file_id)
      assert snapshot.properties == %{"kind" => "file"}
      assert MapSet.to_list(snapshot.labels) == ["Process"]
    end

    test "surfaces a runtime evaluation error as a semantic error" do
      assert {:error, %Error{kind: :semantic}} =
               StreamingGraph.run_query(@graph_id, "MATCH (n) WHERE id(n) = $missing RETURN n")
    end

    test "rejects parameters that are not a map" do
      assert {:error, %Error{kind: :semantic, message: message}} =
               StreamingGraph.run_query(@graph_id, "MATCH (n) RETURN n", "nope")

      assert message =~ "parameters must be a map"
    end
  end

  defp parameter(name), do: %Expression.Parameter{name: name}

  defp variable(name), do: %Expression.Variable{name: name}

  defp property_on(variable_name, key),
    do: %Expression.Property{base: variable(variable_name), key: key}

  defp literal(value), do: %Expression.Literal{value: value}

  defp binary(operator, left, right),
    do: %Expression.Binary{operator: operator, left: left, right: right}

  defp plan_with_columns(steps, columns), do: %Plan{steps: steps, columns: columns}

  defp create_event_edge(graph_id, source_id, target_id),
    do: NodeRouter.apply_edge(graph_id, {source_id, "EVENT", target_id})
end
