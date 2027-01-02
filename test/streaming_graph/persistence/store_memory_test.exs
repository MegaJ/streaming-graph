defmodule StreamingGraph.Persistence.Store.MemoryTest do
  use StreamingGraph.Testing.PersistenceStoreContract,
    adapter: StreamingGraph.Persistence.Store.Memory

  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeId
  alias StreamingGraph.Persistence.Store
  alias StreamingGraph.Testing.PrivateGraph

  describe "lifecycle" do
    test "a graph's own store dies with the graph" do
      graph_id = PrivateGraph.unique_id("memory-store-dies")
      assert {:ok, _graph_supervisor_pid} = Graphs.start_graph(graph_id)

      handle = Store.fetch_store(graph_id)
      node_id = NodeId.from_values(["dies"])
      :ok = Store.put_node_state(handle, node_id, {1, build_node_state(node_id)})

      :ok = Graphs.stop_graph(graph_id)

      assert Graphs.component(graph_id, :persistence_store) == :error
      assert :ets.info(handle.store) == :undefined
    end

    test "a standalone store survives the graph it served", %{graph_id: graph_id} do
      handle = Store.fetch_store(graph_id)
      node_id = NodeId.from_values(["survivor"])
      :ok = Store.put_node_state(handle, node_id, {4, build_node_state(node_id)})

      # A graph started while a live store is registered reuses that store
      # instead of opening its own (section 10.1.1: tests own their topology).
      assert {:ok, _graph_supervisor_pid} = Graphs.start_graph(graph_id)
      assert Store.fetch_store(graph_id) == handle

      :ok = Graphs.stop_graph(graph_id)

      # The graph's process tree is gone; the standalone store stays up.
      assert Graphs.graph_supervisor_pid(graph_id) == nil
      assert {:ok, ^handle} = Graphs.component(graph_id, :persistence_store)
      assert {:ok, {4, _}} = Store.get_node_state(handle, node_id)
    end

    test "a registration whose handle is not a live table fails the store start" do
      graph_id = PrivateGraph.unique_id("memory-store-stale")

      # A live registration holding a handle that is not a running table (for
      # instance from a foreign adapter) is neither reusable nor re-registerable.
      holder =
        spawn(fn ->
          {:ok, _owner} =
            Registry.register(
              Graphs,
              {graph_id, :persistence_store},
              %StreamingGraph.Persistence.Store.Handle{
                adapter: StreamingGraph.Persistence.Store.Memory,
                store: :not_a_table
              }
            )

          Process.sleep(5_000)
        end)

      on_exit(fn -> Process.exit(holder, :kill) end)

      assert_raise RuntimeError, ~r/stale registration was never cleaned up/, fn ->
        start_supervised!(
          Store.child_spec(graph_id, adapter: StreamingGraph.Persistence.Store.Memory)
        )
      end
    end

    test "a stored record whose bytes are corrupt reads as not found", %{handle: handle} do
      node_id = NodeId.from_values(["corrupt"])
      :ok = Store.put_node_state(handle, node_id, {1, build_node_state(node_id)})
      true = :ets.insert(handle.store, {{:node_state, node_id}, "not our envelope"})

      assert Store.get_node_state(handle, node_id) == :not_found
      assert Store.get_node_states(handle, [node_id]) == [:not_found]
    end

    test "a corrupt standing-query row is skipped by list" do
      graph_id = PrivateGraph.unique_id("memory-store-corrupt-list")

      start_supervised!(
        Store.child_spec(graph_id, adapter: StreamingGraph.Persistence.Store.Memory)
      )

      handle = Store.fetch_store(graph_id)

      query = build_standing_query("corrupt-row")
      :ok = Store.put_standing_query(handle, query.standing_query_id, query)
      :ok = Store.put_standing_query(handle, "junk-row", build_standing_query("junk"))
      true = :ets.insert(handle.store, {{:standing_query, "junk-row"}, "not our envelope"})

      listed = Store.list_standing_queries(handle) |> Map.new()
      assert map_size(listed) == 1
      assert same_plan?(listed[query.standing_query_id], query)
    end

    test "highest_seq of a table without the meta row is 0" do
      bare_table = :ets.new(:bare_memory_store, [:set, :ordered_set, :public])

      assert StreamingGraph.Persistence.Store.Memory.highest_seq(bare_table) == 0
    end

    test "scan_node_ids walks past the first 500 rows", %{handle: handle} do
      written =
        for index <- 1..600 do
          node_id = NodeId.from_values(["many", index])
          :ok = Store.put_node_state(handle, node_id, {index, build_node_state(node_id)})
          node_id
        end

      assert Store.scan_node_ids(handle) |> Enum.sort() |> length() == 600
      assert Enum.sort(Store.scan_node_ids(handle)) == Enum.sort(written)
    end
  end
end
