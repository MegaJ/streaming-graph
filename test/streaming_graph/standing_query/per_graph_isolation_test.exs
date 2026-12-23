defmodule StreamingGraph.StandingQuery.PerGraphIsolationTest do
  @moduledoc """
  Isolation guarantees of the per-graph standing-query layer (sg-vuu.3).

  Each test starts two private graph instances and proves that registrations,
  matches, clears, and registry crash restarts stay inside the addressed graph:
  a match in one graph never emits in the other, `Registry.clear/1` touches
  only one table, and a per-graph registry crash restart re-adopts a fresh
  table without disturbing any other graph's table.
  """

  use ExUnit.Case, async: false

  alias StreamingGraph.Graph.Context
  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.Testing

  @event_edge_type "EVENT"

  @poll_interval_in_milliseconds 5
  @default_timeout_in_milliseconds 5_000

  # `{name, label, property}` of every node of the planted exfiltration fixture.
  @fixture_nodes [
    {"file", "File", nil},
    {"write_event", "EndpointEvent", {"type", "WRITE"}},
    {"read_event", "EndpointEvent", {"type", "READ"}},
    {"delete_event", "EndpointEvent", {"type", "DELETE"}},
    {"process", "Process", nil},
    {"send_event", "EndpointEvent", {"type", "SEND"}}
  ]

  # `{source_name, target_name}` of every edge of the planted exfiltration fixture.
  @fixture_edges [
    {"write_event", "file"},
    {"read_event", "file"},
    {"delete_event", "file"},
    {"process", "delete_event"},
    {"process", "send_event"}
  ]

  setup do
    graph_ids = start_graph_pair()

    on_exit(fn ->
      Enum.each(graph_ids, fn graph_id ->
        if Graphs.running?(graph_id), do: :ok = Graphs.stop_graph(graph_id)
      end)
    end)

    {:ok, graph_ids: graph_ids}
  end

  test "two graphs register the same query independently and both emit their own matches", %{
    graph_ids: graph_ids
  } do
    test_pid = self()
    [graph_a_id, graph_b_id] = graph_ids
    run_id = unique_integer()
    file_id = node_id(run_id, "file")
    standing_query = Patterns.exfiltration()

    assert {:ok, "exfiltration"} ==
             Manager.register(graph_a_id, standing_query,
               on_match: fn match -> send(test_pid, {:graph_a_match, match}) end
             )

    assert {:ok, "exfiltration"} ==
             Manager.register(graph_b_id, standing_query,
               on_match: fn match -> send(test_pid, {:graph_b_match, match}) end
             )

    assert {:ok, %Context{standing_query_table: table_a}} = Graphs.context(graph_a_id)
    assert {:ok, %Context{standing_query_table: table_b}} = Graphs.context(graph_b_id)
    assert table_a != table_b

    assert {:ok, ^standing_query} = Registry.get(graph_a_id, "exfiltration")
    assert {:ok, ^standing_query} = Registry.get(graph_b_id, "exfiltration")
    assert [^standing_query] = Registry.all(graph_a_id)
    assert [^standing_query] = Registry.all(graph_b_id)

    # The same node ids in both graphs: node identity is graph-scoped, so the
    # planted fixtures are indistinguishable and only the graph scoping of the
    # standing-query layer can keep their emissions apart.
    assert ^file_id = plant_exfiltration_fixture(graph_a_id, run_id)
    assert ^file_id = plant_exfiltration_fixture(graph_b_id, run_id)
    :ok = Testing.wait_for_quiescence(graph_a_id)
    :ok = Testing.wait_for_quiescence(graph_b_id)

    assert_receive {:graph_a_match, %{"fileId" => ^file_id}}, 1_000
    assert_receive {:graph_b_match, %{"fileId" => ^file_id}}, 1_000
    refute_receive {:graph_a_match, _other}, 50
    refute_receive {:graph_b_match, _other}, 50

    assert [%{"fileId" => ^file_id}] = Manager.matches(graph_a_id, "exfiltration")
    assert [%{"fileId" => ^file_id}] = Manager.matches(graph_b_id, "exfiltration")
    assert MapSet.new([file_id]) == Manager.matched_node_ids(graph_a_id, "exfiltration")
    assert MapSet.new([file_id]) == Manager.matched_node_ids(graph_b_id, "exfiltration")
  end

  test "a match in one graph never emits in the other graph", %{graph_ids: graph_ids} do
    test_pid = self()
    [graph_a_id, graph_b_id] = graph_ids
    run_id = unique_integer()
    file_id = node_id(run_id, "file")

    # Live nodes before any registration, so the broadcast scoping is observable.
    :ok =
      NodeRouter.send_to_node(
        graph_a_id,
        node_id(run_id, "spectator"),
        {:set_property, "up", true}
      )

    :ok =
      NodeRouter.send_to_node(
        graph_b_id,
        node_id(run_id, "spectator"),
        {:set_property, "up", true}
      )

    :ok = Testing.wait_for_quiescence(graph_a_id)
    :ok = Testing.wait_for_quiescence(graph_b_id)

    assert {:ok, "exfiltration"} ==
             Manager.register(graph_a_id, Patterns.exfiltration(),
               on_match: fn match -> send(test_pid, {:graph_a_match, match}) end
             )

    # The registration broadcast reached only graph A's live node.
    graph_a_snapshot = NodeRouter.get_node_snapshot(graph_a_id, node_id(run_id, "spectator"))

    assert Map.has_key?(
             graph_a_snapshot.standing_query_states,
             %SubpatternReference{
               standing_query_id: "exfiltration",
               subpattern_id: "file"
             }
           )

    graph_b_snapshot = NodeRouter.get_node_snapshot(graph_b_id, node_id(run_id, "spectator"))
    assert graph_b_snapshot.standing_query_states == %{}

    # Identical exfiltration data planted in both graphs.
    assert ^file_id = plant_exfiltration_fixture(graph_a_id, run_id)
    assert ^file_id = plant_exfiltration_fixture(graph_b_id, run_id)
    :ok = Testing.wait_for_quiescence(graph_a_id)
    :ok = Testing.wait_for_quiescence(graph_b_id)

    # Graph A emits exactly once; graph B emits and records nothing.
    assert_receive {:graph_a_match, %{"fileId" => ^file_id}}, 1_000
    refute_receive {:graph_a_match, _other}, 50

    assert [%{"fileId" => ^file_id}] = Manager.matches(graph_a_id, "exfiltration")
    assert [] == Manager.matches(graph_b_id, "exfiltration")
    assert MapSet.new() == Manager.matched_node_ids(graph_b_id, "exfiltration")
  end

  test "clear/1 in one graph leaves the other graph's registry intact", %{
    graph_ids: graph_ids
  } do
    [graph_a_id, graph_b_id] = graph_ids
    standing_query = Patterns.exfiltration()
    :ok = Registry.put(graph_a_id, standing_query)
    :ok = Registry.put(graph_b_id, standing_query)

    :ok = Registry.clear(graph_a_id)

    assert :error == Registry.get(graph_a_id, "exfiltration")
    assert [] == Registry.all(graph_a_id)

    assert {:ok, ^standing_query} = Registry.get(graph_b_id, "exfiltration")
    assert [^standing_query] = Registry.all(graph_b_id)
  end

  test "a per-graph registry crash restart re-adopts a fresh table without touching other graphs",
       %{
         graph_ids: graph_ids
       } do
    [graph_a_id, graph_b_id] = graph_ids
    standing_query = Patterns.exfiltration()
    :ok = Registry.put(graph_a_id, standing_query)
    :ok = Registry.put(graph_b_id, standing_query)

    assert {:ok, %Context{standing_query_table: old_table}} = Graphs.context(graph_a_id)
    assert {:ok, %Context{standing_query_table: graph_b_table}} = Graphs.context(graph_b_id)

    # Phase 1 has no heir: killing the owner takes its unnamed ETS table and the
    # stored queries with it. The supervised restart creates a fresh empty table
    # and re-registers it, so later resolutions adopt it (documented in
    # `Registry`'s moduledoc).
    registry_pid = :ets.info(old_table, :owner)
    Process.exit(registry_pid, :kill)
    new_table = await_replaced_table(graph_a_id, old_table)

    assert :ets.info(old_table) == :undefined
    assert :error == Registry.get(graph_a_id, "exfiltration")

    :ok = Registry.put(graph_a_id, standing_query)
    assert {:ok, ^standing_query} = Registry.get(graph_a_id, "exfiltration")
    assert new_table != old_table

    # Other graphs keep their own table, owner, and contents.
    assert :ets.info(graph_b_table) != :undefined
    assert {:ok, ^graph_b_table} = Graphs.component(graph_b_id, :standing_query_registry)
    assert {:ok, ^standing_query} = Registry.get(graph_b_id, "exfiltration")
  end

  # Starts two fresh graph instances and returns their ids.
  @spec start_graph_pair() :: [Graphs.graph_id()]
  defp start_graph_pair do
    graph_ids = [
      "standing-query-isolation-a-#{unique_integer()}",
      "standing-query-isolation-b-#{unique_integer()}"
    ]

    Enum.each(graph_ids, fn graph_id ->
      assert {:ok, _graph_supervisor_pid} = Graphs.start_graph(graph_id)
    end)

    graph_ids
  end

  # Plants the full exfiltration sequence in the addressed graph and returns the
  # planted file's node id.
  @spec plant_exfiltration_fixture(Graphs.graph_id(), integer()) :: NodeId.t()
  defp plant_exfiltration_fixture(graph_id, run_id) do
    Enum.each(@fixture_nodes, fn {name, label, property} ->
      plant_fixture_node(graph_id, run_id, {name, label, property})
    end)

    Enum.each(@fixture_edges, fn {source_name, target_name} ->
      :ok =
        NodeRouter.create_edge(graph_id, %{
          source_id: node_id(run_id, source_name),
          edge_type: @event_edge_type,
          target_id: node_id(run_id, target_name)
        })
    end)

    node_id(run_id, "file")
  end

  # Creates one fixture node with its label and optional property.
  @spec plant_fixture_node(
          Graphs.graph_id(),
          integer(),
          {String.t(), String.t(), {String.t(), term()} | nil}
        ) :: :ok
  defp plant_fixture_node(graph_id, run_id, {name, label, property}) do
    node_id = node_id(run_id, name)
    :ok = NodeRouter.send_to_node(graph_id, node_id, {:add_label, label})

    case property do
      nil ->
        :ok

      {property_key, value} ->
        :ok = NodeRouter.send_to_node(graph_id, node_id, {:set_property, property_key, value})
    end
  end

  # Polls until the addressed graph's registry component is no longer the old
  # table and the old table is gone, then returns the adopted table ref.
  @spec await_replaced_table(Graphs.graph_id(), :ets.tid()) :: :ets.tid()
  defp await_replaced_table(graph_id, old_table) do
    deadline = System.monotonic_time(:millisecond) + @default_timeout_in_milliseconds
    await_replaced_table(graph_id, old_table, deadline)
  end

  @spec await_replaced_table(Graphs.graph_id(), :ets.tid(), integer()) :: :ets.tid()
  defp await_replaced_table(graph_id, old_table, deadline) do
    replaced? =
      case Graphs.component(graph_id, :standing_query_registry) do
        {:ok, new_table} -> new_table != old_table and :ets.info(old_table) == :undefined
        :error -> false
      end

    cond do
      replaced? ->
        {:ok, new_table} = Graphs.component(graph_id, :standing_query_registry)
        new_table

      System.monotonic_time(:millisecond) >= deadline ->
        raise RuntimeError,
              "timed out waiting for the restarted standing-query registry of graph " <>
                "#{inspect(graph_id)} to adopt a fresh table"

      true ->
        Process.sleep(@poll_interval_in_milliseconds)
        await_replaced_table(graph_id, old_table, deadline)
    end
  end

  @spec node_id(integer(), String.t()) :: NodeId.t()
  defp node_id(run_id, name), do: NodeId.from_values(["standing-query-isolation", run_id, name])

  @spec unique_integer() :: integer()
  defp unique_integer, do: System.unique_integer([:positive])
end
