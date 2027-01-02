defmodule StreamingGraph.GraphsTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Graph.Context
  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Persistence.Store.Handle
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry, as: StandingQueryRegistry
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("graphs-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  describe "component/2" do
    test "resolves a live component or returns :error" do
      assert {:ok, supervisor_pid} = Graphs.component(@graph_id, :node_supervisor)
      assert is_pid(supervisor_pid)

      assert :error ==
               Graphs.component("graphs-test-missing-#{unique_integer()}", :node_supervisor)
    end
  end

  describe "fetch_component/2" do
    test "resolves each live component of the host-owned graph" do
      assert is_pid(Graphs.fetch_component(@graph_id, :node_supervisor))

      assert :ets.info(Graphs.fetch_component(@graph_id, :standing_query_registry)) !=
               :undefined

      assert is_reference(Graphs.fetch_component(@graph_id, :in_flight_counter))
      assert is_pid(Graphs.fetch_component(@graph_id, :standing_query_manager))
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

    test "raises for a component that is not registered for a partially registered graph" do
      graph_id = "graphs-test-partial-#{unique_integer()}"
      :ok = Graphs.register_component(graph_id, :node_supervisor, self())

      assert_raise ArgumentError,
                   ~r/component :graph_supervisor of graph "#{graph_id}" is not running/,
                   fn ->
                     Graphs.fetch_component(graph_id, :graph_supervisor)
                   end
    end
  end

  describe "fetch_context/1" do
    test "builds a context of the host-owned graph's live handles for inspection" do
      assert %Context{} = context = Graphs.fetch_context(@graph_id)

      assert context.graph_id == @graph_id
      assert context.node_registry == Graphs.fetch_component(@graph_id, :node_registry)
      assert context.node_table == Graphs.fetch_component(@graph_id, :node_table)

      assert context.node_supervisor ==
               Graphs.fetch_component(@graph_id, :node_supervisor)

      assert context.standing_query_table ==
               Graphs.fetch_component(@graph_id, :standing_query_registry)

      assert context.in_flight_counter ==
               Graphs.fetch_component(@graph_id, :in_flight_counter)

      assert context.standing_query_manager ==
               Graphs.fetch_component(@graph_id, :standing_query_manager)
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

      # Register stand-ins for the remaining components so fetch_context can
      # resolve the full struct for this node registry alone.
      :ok = Graphs.register_component(graph_id, :node_supervisor, self())
      :ok = Graphs.register_component(graph_id, :standing_query_registry, :fake_table)
      :ok = Graphs.register_component(graph_id, :in_flight_counter, :atomics.new(1, []))
      :ok = Graphs.register_component(graph_id, :standing_query_manager, self())

      :ok =
        Graphs.register_component(graph_id, :persistence_store, %Handle{
          adapter: StreamingGraph.Persistence.Store.Memory,
          store: :fake_table
        })

      assert %Context{} = context = Graphs.fetch_context(graph_id)
      assert context.graph_id == graph_id
      assert context.node_registry == registry_pid
      assert context.node_table == Graphs.fetch_component(graph_id, :node_table)
      refute context.node_table == Graphs.fetch_component(@graph_id, :node_table)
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
      assert @graph_id in Graphs.list_graph_ids()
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

  describe "start_graph/1 and stop_graph/1" do
    test "starts a graph whose components are separate from the host-owned graph's" do
      graph_id = "graphs-test-private-#{unique_integer()}"

      assert {:ok, graph_supervisor_pid} = Graphs.start_graph(graph_id)
      assert Process.alive?(graph_supervisor_pid)
      assert graph_supervisor_pid == Graphs.graph_supervisor_pid(graph_id)

      assert %Context{} = context = Graphs.fetch_context(graph_id)
      assert %Context{} = baseline_context = Graphs.fetch_context(@graph_id)

      assert context.node_registry != baseline_context.node_registry
      assert context.node_table != baseline_context.node_table
      assert context.node_supervisor != baseline_context.node_supervisor
      assert context.standing_query_table != baseline_context.standing_query_table
      assert context.in_flight_counter != baseline_context.in_flight_counter
      assert context.standing_query_manager != baseline_context.standing_query_manager

      assert :ok = Graphs.stop_graph(graph_id)
      refute Graphs.running?(graph_id)
      assert {:error, :not_running} == Graphs.stop_graph(graph_id)
      assert :error == Graphs.component(graph_id, :node_registry)
    end

    test "starting an already running graph reports the running supervisor" do
      graph_id = "graphs-test-double-start-#{unique_integer()}"

      assert {:ok, graph_supervisor_pid} = Graphs.start_graph(graph_id)
      assert {:error, {:already_started, ^graph_supervisor_pid}} = Graphs.start_graph(graph_id)

      :ok = Graphs.stop_graph(graph_id)
    end

    test "starting a graph reports a failure from the graph supervisor" do
      graph_id = "graphs-test-start-failure-#{unique_integer()}"
      :ok = Graphs.register_component(graph_id, :node_table, self())

      assert {:error, _reason} = Graphs.start_graph(graph_id)
      await_graph_supervisor_unregistered(graph_id)
      refute Graphs.running?(graph_id)
    end

    test "starting a graph clears a stale child specification left by a partial stop" do
      graph_id = "graphs-test-stale-spec-#{unique_integer()}"

      assert {:ok, first_graph_supervisor_pid} = Graphs.start_graph(graph_id)

      assert :ok =
               Supervisor.terminate_child(
                 StreamingGraph.Supervisor,
                 StreamingGraph.Graph.Supervisor.child_id(graph_id)
               )

      await_components_unregistered(graph_id)
      refute Graphs.running?(graph_id)

      assert {:ok, second_graph_supervisor_pid} = Graphs.start_graph(graph_id)
      assert Process.alive?(second_graph_supervisor_pid)
      assert second_graph_supervisor_pid != first_graph_supervisor_pid
      assert Graphs.running?(graph_id)

      assert :ok = Graphs.stop_graph(graph_id)
    end

    test "starting a graph whose id is already registered by another supervisor returns an error" do
      graph_id = "graphs-test-external-#{unique_integer()}"

      host_graph_supervisor_pid = start_supervised!({StreamingGraph.Graph.Supervisor, graph_id})

      assert Graphs.running?(graph_id)

      assert {:error, {:already_started, ^host_graph_supervisor_pid}} =
               Graphs.start_graph(graph_id)

      assert Graphs.running?(graph_id)
    end

    test "stopping a host-owned graph reports it as not managed and leaves it running" do
      graph_id = "graphs-test-host-owned-#{unique_integer()}"

      host_graph_supervisor_pid = start_supervised!({StreamingGraph.Graph.Supervisor, graph_id})

      assert {:error, :not_managed} = Graphs.stop_graph(graph_id)
      assert Graphs.running?(graph_id)
      assert Process.alive?(host_graph_supervisor_pid)
      assert Graphs.graph_supervisor_pid(graph_id) == host_graph_supervisor_pid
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
      assert {:ok, ^standing_query} = StandingQueryRegistry.get(graph_id, "exfiltration")
      assert [standing_query] == StandingQueryRegistry.all(graph_id)

      assert :ok = Manager.notify_match(graph_id, "exfiltration", root_id)
      assert :ok = Testing.wait_for_quiescence(graph_id, 1_000)

      assert [%{"fileId" => ^root_id}] = Manager.matches(graph_id, "exfiltration")
      assert MapSet.new([root_id]) == Manager.matched_node_ids(graph_id, "exfiltration")

      assert :error == StandingQueryRegistry.get(@graph_id, "exfiltration")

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

      assert [^node_id] =
               NodeRegistry.list_node_ids(Graphs.fetch_component(graph_id, :node_table))

      assert %Context{} = context = Graphs.fetch_context(graph_id)
      standing_query_table = context.standing_query_table
      node_table = context.node_table
      assert [{^node_id, node_pid}] = :ets.lookup(node_table, node_id)
      assert is_pid(node_pid)

      assert :ok = Graphs.stop_graph(graph_id)

      refute Graphs.running?(graph_id)
      assert :error == Graphs.component(graph_id, :in_flight_counter)
      assert :ets.info(standing_query_table) == :undefined
      assert :ets.info(node_table) == :undefined
      refute Process.alive?(node_pid)
    end
  end

  describe "two graphs with the same node id" do
    test "hold independent state and independent registries" do
      graph_id = "graphs-test-same-node-#{unique_integer()}"
      node_id = NodeId.from_values(["graphs-test-shared-node", unique_integer()])

      assert {:ok, _graph_supervisor_pid} = Graphs.start_graph(graph_id)

      assert :ok =
               NodeRouter.send_to_node(
                 @graph_id,
                 node_id,
                 {:set_property, "owner", "baseline"}
               )

      assert :ok =
               NodeRouter.send_to_node(graph_id, node_id, {:set_property, "owner", graph_id})

      assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
      assert :ok = Testing.wait_for_quiescence(graph_id, 1_000)

      baseline_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)
      private_snapshot = NodeRouter.get_node_snapshot(graph_id, node_id)

      assert baseline_snapshot.properties == %{"owner" => "baseline"}
      assert private_snapshot.properties == %{"owner" => graph_id}
      assert baseline_snapshot != private_snapshot

      private_table = Graphs.fetch_component(graph_id, :node_table)
      baseline_table = Graphs.fetch_component(@graph_id, :node_table)

      assert [node_id] == NodeRegistry.list_node_ids(private_table)

      assert :ok = Graphs.stop_graph(graph_id)

      assert :ets.info(private_table) == :undefined
      assert node_id in NodeRegistry.list_node_ids(baseline_table)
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
               NodeRouter.apply_edge(graph_id, {source_id, "EVENT", target_id})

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

  defp await_graph_supervisor_unregistered(graph_id) do
    if Graphs.running?(graph_id) do
      Process.sleep(5)
      await_graph_supervisor_unregistered(graph_id)
    else
      :ok
    end
  end

  defp await_components_unregistered(graph_id) do
    if graph_id in Graphs.list_graph_ids() do
      Process.sleep(5)
      await_components_unregistered(graph_id)
    else
      :ok
    end
  end

  defp unique_integer, do: System.unique_integer([:positive])
end
