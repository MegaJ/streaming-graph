defmodule StreamingGraph.GraphsTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Graph.Context
  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Testing

  @default_graph_id StreamingGraph.default_graph_id()

  describe "context/1" do
    test "the default graph exists at boot with every component resolved" do
      assert {:ok, %Context{} = context} = Graphs.context(@default_graph_id)

      assert context.graph_id == @default_graph_id
      assert context.node_registry == StreamingGraph.NodeRegistry

      assert Process.alive?(context.node_supervisor)
      assert :ets.info(context.standing_query_table) != :undefined
      assert is_reference(elem(context.in_flight_counter, 1))
      assert Process.alive?(context.standing_query_manager)
    end

    test "returns :error for a graph id that was never started" do
      assert :error == Graphs.context("graphs-test-never-started-#{unique_integer()}")
    end
  end

  describe "fetch_context/1" do
    test "raises when the addressed graph is not running" do
      assert_raise ArgumentError, ~r/graph "graphs-test-missing-.*" is not running/, fn ->
        Graphs.fetch_context("graphs-test-missing-#{unique_integer()}")
      end
    end
  end

  describe "component/2 and list_graph_ids/0" do
    test "round-trip a component registration and list the graph" do
      graph_id = "graphs-test-components-#{unique_integer()}"

      refute graph_id in Graphs.list_graph_ids()

      :ok = Graphs.register_component(graph_id, :node_supervisor, self())

      assert {:ok, self()} == Graphs.component(graph_id, :node_supervisor)
      assert :error == Graphs.component(graph_id, :in_flight_counter)
      assert graph_id in Graphs.list_graph_ids()
      assert @default_graph_id in Graphs.list_graph_ids()
    end
  end

  describe "NodeRouter graph-id entry points" do
    test "apply writes, snapshots, and edge creation inside the addressed graph only" do
      graph_id = @default_graph_id
      source_id = NodeId.from_values(["graphs-test-router-source", unique_integer()])
      target_id = NodeId.from_values(["graphs-test-router-target", unique_integer()])

      assert :ok =
               NodeRouter.apply_write_operations(graph_id, source_id, [
                 {:add_label, "Source"},
                 {:set_property, "side", "source"}
               ])

      assert :ok =
               NodeRouter.create_edge(graph_id, %{
                 source_id: source_id,
                 edge_type: "EVENT",
                 target_id: target_id
               })

      assert :ok = Testing.wait_for_quiescence(1_000)

      source_snapshot = NodeRouter.get_node_snapshot(graph_id, source_id)
      target_snapshot = NodeRouter.get_node_snapshot(graph_id, target_id)

      assert MapSet.to_list(source_snapshot.labels) == ["Source"]
      assert source_snapshot.properties == %{"side" => "source"}

      assert MapSet.to_list(source_snapshot.half_edges) == [
               {:outgoing, "EVENT", target_id}
             ]

      assert MapSet.to_list(target_snapshot.half_edges) == [
               {:incoming, "EVENT", source_id}
             ]
    end
  end

  defp unique_integer, do: System.unique_integer([:positive])
end
