defmodule StreamingGraph.GraphsTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Graph.Context
  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeRegistry

  @default_graph_id StreamingGraph.default_graph_id()

  describe "fetch_component/2" do
    test "resolves each live component of the default graph" do
      assert is_pid(Graphs.fetch_component(@default_graph_id, :node_supervisor))

      assert :ets.info(Graphs.fetch_component(@default_graph_id, :standing_query_registry)) !=
               :undefined

      assert is_reference(elem(Graphs.fetch_component(@default_graph_id, :in_flight_counter), 1))
      assert is_pid(Graphs.fetch_component(@default_graph_id, :standing_query_manager))
    end

    test "raises for a component of a graph that was never started" do
      assert_raise ArgumentError,
                   ~r/component :node_supervisor of graph "graphs-test-missing-.*" is not running/,
                   fn ->
                     Graphs.fetch_component(
                       "graphs-test-missing-#{unique_integer()}",
                       :node_supervisor
                     )
                   end
    end

    test "raises for a component that is not registered for a running graph" do
      assert_raise ArgumentError,
                   ~r/component :graph_supervisor of graph "#{@default_graph_id}" is not running/,
                   fn ->
                     Graphs.fetch_component(@default_graph_id, :graph_supervisor)
                   end
    end
  end

  describe "fetch_context/1" do
    test "builds a context of the default graph's live handles for inspection" do
      assert %Context{} = context = Graphs.fetch_context(@default_graph_id)

      assert context.graph_id == @default_graph_id
      assert context.node_registry == Graphs.fetch_component(@default_graph_id, :node_registry)
      assert context.node_table == Graphs.fetch_component(@default_graph_id, :node_table)

      assert context.node_supervisor ==
               Graphs.fetch_component(@default_graph_id, :node_supervisor)

      assert context.standing_query_table ==
               Graphs.fetch_component(@default_graph_id, :standing_query_registry)

      assert context.in_flight_counter ==
               Graphs.fetch_component(@default_graph_id, :in_flight_counter)

      assert context.standing_query_manager ==
               Graphs.fetch_component(@default_graph_id, :standing_query_manager)
    end

    test "raises when the addressed graph is not running" do
      assert_raise ArgumentError,
                   ~r/component :node_registry of graph "graphs-test-missing-.*" is not running/,
                   fn ->
                     Graphs.fetch_context("graphs-test-missing-#{unique_integer()}")
                   end
    end

    test "builds independent contexts for two running node registries" do
      graph_id = "graphs-test-context-#{unique_integer()}"
      {:ok, registry_pid} = NodeRegistry.start_link(graph_id)
      on_exit(fn -> if Process.alive?(registry_pid), do: GenServer.stop(registry_pid) end)

      # 2b only makes node components per-graph; register the still-singleton
      # components as stand-ins so fetch_context can resolve the full struct.
      :ok = Graphs.register_component(graph_id, :node_supervisor, self())
      :ok = Graphs.register_component(graph_id, :standing_query_registry, :fake_table)
      :ok = Graphs.register_component(graph_id, :in_flight_counter, :counters.new(1, []))
      :ok = Graphs.register_component(graph_id, :standing_query_manager, self())

      assert %Context{} = context = Graphs.fetch_context(graph_id)
      assert context.graph_id == graph_id
      assert context.node_registry == registry_pid
      assert context.node_table == Graphs.fetch_component(graph_id, :node_table)
      refute context.node_table == Graphs.fetch_component(@default_graph_id, :node_table)
      assert context.node_supervisor == self()
    end
  end

  describe "via_tuple/2, register_component/3 and list_graph_ids/0" do
    test "round-trip a component registration and list the graph" do
      graph_id = "graphs-test-components-#{unique_integer()}"

      refute graph_id in Graphs.list_graph_ids()

      :ok = Graphs.register_component(graph_id, :node_supervisor, self())

      assert self() == Graphs.fetch_component(graph_id, :node_supervisor)
      assert graph_id in Graphs.list_graph_ids()
      assert @default_graph_id in Graphs.list_graph_ids()
    end

    test "names a per-graph process through this registry without dynamic atoms" do
      graph_id = "graphs-test-name-#{unique_integer()}"
      name = Graphs.via_tuple(graph_id, :node_registry)

      assert {:via, Registry, {Graphs, {^graph_id, :node_registry}}} = name
      refute graph_id in Graphs.list_graph_ids()

      {:ok, pid} = GenServer.start_link(RegistryNameTestProcess, :ok, name: name)
      assert GenServer.whereis(name) == pid
      assert graph_id in Graphs.list_graph_ids()

      GenServer.stop(pid)
    end
  end

  defp unique_integer, do: System.unique_integer([:positive])
end

defmodule RegistryNameTestProcess do
  use GenServer

  def init(:ok), do: {:ok, :ok}
end
