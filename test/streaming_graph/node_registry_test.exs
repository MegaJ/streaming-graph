defmodule StreamingGraph.NodeRegistryTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("node-registry-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "the addressed graph's node registry owns an ETS table registered in Graphs" do
    table = Graphs.fetch_component(@graph_id, :node_table)

    assert :ets.info(table)[:owner] ==
             GenServer.whereis(Graphs.via_tuple(@graph_id, :node_registry))

    assert is_pid(GenServer.whereis(Graphs.via_tuple(@graph_id, :node_registry)))
  end

  test "two graphs hold the same node id independently" do
    graph_id = "node-registry-test-#{unique_integer()}"
    {:ok, registry_pid} = NodeRegistry.start_link(graph_id)
    on_exit(fn -> if Process.alive?(registry_pid), do: GenServer.stop(registry_pid) end)

    node_id = NodeId.from_values(["node-registry-test-shared"])
    baseline_table = Graphs.fetch_component(@graph_id, :node_table)
    other_table = Graphs.fetch_component(graph_id, :node_table)

    refute baseline_table == other_table
    assert nil == GenServer.whereis(NodeRegistry.via_tuple(baseline_table, node_id))
    assert nil == GenServer.whereis(NodeRegistry.via_tuple(other_table, node_id))

    {:ok, baseline_node} =
      GenServer.start_link(NodeRegistryTestProcess, :ok,
        name: NodeRegistry.via_tuple(baseline_table, node_id)
      )

    {:ok, other_node} =
      GenServer.start_link(NodeRegistryTestProcess, :ok,
        name: NodeRegistry.via_tuple(other_table, node_id)
      )

    assert GenServer.whereis(NodeRegistry.via_tuple(baseline_table, node_id)) == baseline_node
    assert GenServer.whereis(NodeRegistry.via_tuple(other_table, node_id)) == other_node
    assert [{^node_id, ^baseline_node}] = :ets.lookup(baseline_table, node_id)
    assert [{^node_id, ^other_node}] = :ets.lookup(other_table, node_id)
    assert node_id in NodeRegistry.list_node_ids(baseline_table)
    assert node_id in NodeRegistry.list_node_ids(other_table)
  end

  test "concurrent starters of the same node elect one winner" do
    table = Graphs.fetch_component(@graph_id, :node_table)
    node_id = NodeId.from_values(["node-registry-test-race-#{unique_integer()}"])
    name = NodeRegistry.via_tuple(table, node_id)

    results =
      1..8
      |> Task.async_stream(fn _ ->
        GenServer.start_link(NodeRegistryTestProcess, :ok, name: name)
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert [winner] = for({:ok, pid} <- results, do: pid)

    assert Enum.all?(results, fn
             {:ok, ^winner} -> true
             {:error, {:already_started, ^winner}} -> true
             _ -> false
           end)

    assert Process.alive?(winner)
    GenServer.stop(winner)
  end

  test "a killed node's stale entry is removed so the node can restart" do
    table = Graphs.fetch_component(@graph_id, :node_table)
    node_id = NodeId.from_values(["node-registry-test-kill-#{unique_integer()}"])
    name = NodeRegistry.via_tuple(table, node_id)

    {:ok, pid} = GenServer.start_link(NodeRegistryTestProcess, :ok, name: name)
    Process.unlink(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    # The monitor's DOWN cleanup removes the stale entry, allowing a fresh
    # node with the same id to register in the same table.
    assert eventually(fn -> GenServer.whereis(name) == nil end)
    {:ok, new_pid} = GenServer.start_link(NodeRegistryTestProcess, :ok, name: name)
    assert GenServer.whereis(name) == new_pid
    GenServer.stop(new_pid)
  end

  test "the via send callback delivers to a registered node and raises for an unknown one" do
    table = Graphs.fetch_component(@graph_id, :node_table)
    node_id = NodeId.from_values(["node-registry-test-via-#{unique_integer()}"])
    name = NodeRegistry.via_tuple(table, node_id)

    {:ok, pid} = GenServer.start_link(NodeRegistryTestProcess, :ok, name: name)
    assert :ok = GenServer.cast(name, {:ping, self()})
    assert_receive :pong
    assert pid == GenServer.whereis(name)
    GenServer.stop(pid)

    unknown_id = NodeId.from_values(["node-registry-test-via-unknown-#{unique_integer()}"])

    assert_raise ArgumentError, ~r/argument error/, fn ->
      NodeRegistry.send({table, unknown_id}, :ping)
    end
  end

  test "register_name is idempotent for the owner and unregister_name drops its own entry" do
    table = Graphs.fetch_component(@graph_id, :node_table)
    node_id = NodeId.from_values(["node-registry-test-claim-#{unique_integer()}"])
    via_name = NodeRegistry.via_tuple(table, node_id)
    name = {table, node_id}

    assert :yes = NodeRegistry.register_name(name, self())
    assert :yes = NodeRegistry.register_name(name, self())

    {:ok, other_pid} = GenServer.start_link(NodeRegistryTestProcess, :ok)
    assert :no = NodeRegistry.register_name(name, other_pid)

    assert :ok = NodeRegistry.unregister_name(name)
    assert :ok = NodeRegistry.unregister_name(name)
    assert [] == :ets.lookup(table, node_id)

    assert :yes = NodeRegistry.register_name(name, other_pid)
    assert [{^node_id, ^other_pid}] = :ets.lookup(table, node_id)
    assert other_pid == GenServer.whereis(via_name)

    GenServer.stop(other_pid)
    assert eventually(fn -> [] == :ets.lookup(table, node_id) end)
  end

  defp eventually(fun), do: eventually(fun, 50)

  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(5)
      eventually(fun, attempts - 1)
    end
  end

  defp unique_integer, do: System.unique_integer([:positive])
end
