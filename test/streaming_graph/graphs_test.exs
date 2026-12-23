defmodule StreamingGraph.GraphsTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Graph.Context
  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.Testing

  @default_graph_id StreamingGraph.default_graph_id()

  describe "context/1" do
    test "the default graph exists at boot with every component resolved" do
      assert {:ok, %Context{} = context} = Graphs.context(@default_graph_id)

      assert context.graph_id == @default_graph_id
      assert context.node_registry == StreamingGraph.NodeRegistry

      assert Process.alive?(context.node_supervisor)
      assert :ets.info(context.standing_query_table) != :undefined
      assert 0 == InFlightCounter.read(context.graph_id)
      assert Process.alive?(context.standing_query_manager)
    end

    test "returns :error for a graph id that was never started" do
      assert :error == Graphs.context("graphs-test-never-started-#{unique_integer()}")
    end
  end

  describe "start_graph/1 and stop_graph/1" do
    test "starts a graph whose components are separate from the default graph's" do
      graph_id = "graphs-test-private-#{unique_integer()}"

      assert {:ok, graph_supervisor_pid} = Graphs.start_graph(graph_id)
      assert Process.alive?(graph_supervisor_pid)
      assert graph_supervisor_pid == Graphs.graph_supervisor_pid(graph_id)

      assert {:ok, %Context{} = context} = Graphs.context(graph_id)
      assert {:ok, %Context{} = default_context} = Graphs.context(@default_graph_id)

      assert context.node_supervisor != default_context.node_supervisor
      assert context.standing_query_table != default_context.standing_query_table
      assert context.in_flight_counter != default_context.in_flight_counter
      assert context.standing_query_manager != default_context.standing_query_manager

      assert :ok = Graphs.stop_graph(graph_id)
      assert :error == Graphs.context(graph_id)
      assert Graphs.graph_supervisor_pid(graph_id) == nil
    end

    test "starting an already running graph reports the running supervisor" do
      graph_id = "graphs-test-double-start-#{unique_integer()}"

      assert {:ok, graph_supervisor_pid} = Graphs.start_graph(graph_id)
      assert {:error, {:already_started, ^graph_supervisor_pid}} = Graphs.start_graph(graph_id)

      :ok = Graphs.stop_graph(graph_id)
    end

    test "stopping an unknown graph reports it as not running" do
      assert {:error, :not_running} ==
               Graphs.stop_graph("graphs-test-unknown-#{unique_integer()}")
    end
  end

  describe "running?/1 and list_graph_ids/0" do
    test "track which graphs are running" do
      graph_id = "graphs-test-running-#{unique_integer()}"

      refute Graphs.running?(graph_id)
      refute graph_id in Graphs.list_graph_ids()

      assert {:ok, _graph_supervisor_pid} = Graphs.start_graph(graph_id)
      assert Graphs.running?(graph_id)
      assert graph_id in Graphs.list_graph_ids()

      :ok = Graphs.stop_graph(graph_id)
      refute Graphs.running?(graph_id)
      refute graph_id in Graphs.list_graph_ids()
    end
  end

  describe "fetch_context/1" do
    test "raises when the addressed graph is not running" do
      assert_raise ArgumentError, ~r/graph "graphs-test-missing-.*" is not running/, fn ->
        Graphs.fetch_context("graphs-test-missing-#{unique_integer()}")
      end
    end
  end

  describe "StreamingGraph.start_graph/1 and StreamingGraph.stop_graph/1" do
    test "manage a graph instance through the top-level module" do
      graph_id = "graphs-test-top-level-#{unique_integer()}"

      assert {:ok, graph_supervisor_pid} = StreamingGraph.start_graph(graph_id)
      assert Process.alive?(graph_supervisor_pid)

      assert :ok = StreamingGraph.stop_graph(graph_id)
      assert {:error, :not_running} == StreamingGraph.stop_graph(graph_id)
    end
  end

  describe "per-graph standing queries" do
    test "registration, matches, and counters stay inside the addressed graph" do
      graph_id = "graphs-test-standing-query-#{unique_integer()}"
      root_id = NodeId.from_values(["graphs-test-standing-query-root", unique_integer()])
      standing_query = Patterns.exfiltration()

      assert {:ok, _graph_supervisor_pid} = Graphs.start_graph(graph_id)
      assert :ok = NodeRouter.send_to_node(graph_id, root_id, {:set_property, "path", "/etc"})

      assert {:ok, "exfiltration"} = Manager.register(graph_id, standing_query)
      assert {:ok, ^standing_query} = Registry.get(graph_id, "exfiltration")
      assert [standing_query] == Registry.all(graph_id)

      assert :ok = Manager.notify_match(graph_id, "exfiltration", root_id)
      assert :ok = Testing.wait_for_quiescence(graph_id, 1_000)

      assert [%{"fileId" => ^root_id}] = Manager.matches(graph_id, "exfiltration")
      assert MapSet.new([root_id]) == Manager.matched_node_ids(graph_id, "exfiltration")

      assert :error == Registry.get(@default_graph_id, "exfiltration")

      assert :ok = Graphs.stop_graph(graph_id)
    end
  end

  describe "stopping a graph" do
    test "kills its node processes, standing-query table, and in-flight counter" do
      graph_id = "graphs-test-stop-#{unique_integer()}"
      node_id = NodeId.from_values(["graphs-test-stop-node", unique_integer()])

      assert {:ok, _graph_supervisor_pid} = Graphs.start_graph(graph_id)
      assert :ok = NodeRouter.send_to_node(graph_id, node_id, {:add_label, "Doomed"})
      assert :ok = Testing.wait_for_quiescence(graph_id, 1_000)

      assert [^node_id] = NodeRegistry.list_node_ids(graph_id)
      assert {:ok, %Context{} = context} = Graphs.context(graph_id)
      standing_query_table = context.standing_query_table

      assert :ok = Graphs.stop_graph(graph_id)

      assert :error == Graphs.context(graph_id)
      assert :error == Graphs.component(graph_id, :in_flight_counter)
      assert [] == NodeRegistry.list_node_ids(graph_id)
      assert GenServer.whereis(NodeRegistry.via_tuple(graph_id, node_id)) == nil
      assert :ets.info(standing_query_table) == :undefined
    end
  end

  describe "two graphs with the same node id" do
    test "hold independent state and independent registries" do
      graph_id = "graphs-test-same-node-#{unique_integer()}"
      node_id = NodeId.from_values(["graphs-test-shared-node", unique_integer()])

      assert {:ok, _graph_supervisor_pid} = Graphs.start_graph(graph_id)

      assert :ok =
               NodeRouter.send_to_node(
                 @default_graph_id,
                 node_id,
                 {:set_property, "owner", "default"}
               )

      assert :ok =
               NodeRouter.send_to_node(graph_id, node_id, {:set_property, "owner", graph_id})

      assert :ok = Testing.wait_for_quiescence(1_000)

      default_snapshot = NodeRouter.get_node_snapshot(@default_graph_id, node_id)
      private_snapshot = NodeRouter.get_node_snapshot(graph_id, node_id)

      assert default_snapshot.properties == %{"owner" => "default"}
      assert private_snapshot.properties == %{"owner" => graph_id}
      assert default_snapshot != private_snapshot

      assert [node_id] == NodeRegistry.list_node_ids(graph_id)

      assert :ok = Graphs.stop_graph(graph_id)

      assert [] == NodeRegistry.list_node_ids(graph_id)
      assert node_id in NodeRegistry.list_node_ids(@default_graph_id)
    end
  end

  describe "NodeRouter graph-id entry points" do
    test "apply writes, snapshots, and edge creation inside the addressed graph only" do
      graph_id = "graphs-test-router-#{unique_integer()}"
      source_id = NodeId.from_values(["graphs-test-router-source", unique_integer()])
      target_id = NodeId.from_values(["graphs-test-router-target", unique_integer()])

      assert {:ok, _graph_supervisor_pid} = Graphs.start_graph(graph_id)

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

      assert :ok = Testing.wait_for_quiescence(graph_id, 1_000)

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

      assert :ok = InFlightCounter.increment(graph_id)
      assert 1 == InFlightCounter.read(graph_id)
      assert :ok = InFlightCounter.decrement(graph_id)

      assert :ok = Graphs.stop_graph(graph_id)
    end
  end

  defp unique_integer, do: System.unique_integer([:positive])
end
