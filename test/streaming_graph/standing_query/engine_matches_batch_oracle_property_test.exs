defmodule StreamingGraph.StandingQuery.EngineMatchesBatchOraclePropertyTest do
  @moduledoc """
  Property/oracle test for the M4 standing-query invariant.

  The incremental engine must produce the same root match set as
  `StreamingGraph.Testing.BatchMatcher` for the same graph and standing query.
  For each generated case, the graph is fixed while write delivery is shuffled
  and may include duplicate operations to exercise idempotence/duplicate-delivery
  behavior.

  The current generator family covers random tree-shaped patterns over small
  random graphs. That is coverage for this invariant, not the invariant itself.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.BatchMatcher
  alias StreamingGraph.Testing.StandingQueryOracleGenerators

  @default_graph_id StreamingGraph.default_graph_id()

  @moduletag timeout: 300_000
  @default_max_runs 100

  setup do
    Registry.clear()
    Manager.clear(@default_graph_id)
    assert :ok = Testing.clear_live_nodes()

    on_exit(fn ->
      Registry.clear()
      Manager.clear(@default_graph_id)
      assert :ok = Testing.clear_live_nodes()
    end)

    :ok
  end

  property "incremental engine matches the brute-force oracle over random graphs and write orders" do
    max_runs = max_runs()

    check all(
            generated <- StandingQueryOracleGenerators.oracle_case(),
            shuffled_operations <- shuffled_with_duplicates(generated.operations),
            max_runs: max_runs
          ) do
      # Register before writes so the engine processes the same facts as the oracle,
      # but in a random order and with duplicate deliveries.
      assert {:ok, standing_query_id} =
               Manager.register(@default_graph_id, generated.standing_query)

      # TODO(https://github.com/MegaJ/streaming-graph/issues/69): this materializes
      # every node in the oracle graph map, including isolated nodes with no
      # generated operations (nil type, no incident edges). Without this, such a
      # node never receives a message, so it is never lazily started and never
      # evaluates registered root standing queries; BatchMatcher can still match it
      # (e.g. root with no predicates/children). This is a fixture-invariant
      # mismatch (oracle includes undeclared-to-engine nodes), not a lazy-creation
      # bug. Revisit when deciding how oracle cases represent "existing" nodes.
      Enum.each(Map.keys(generated.graph), fn node_id ->
        _snapshot = NodeRouter.get_node_snapshot(node_id)
      end)

      Enum.each(shuffled_operations, fn {node_id, operation} ->
        :ok = NodeRouter.send_to_node(node_id, operation)
      end)

      assert :ok = Testing.wait_for_quiescence(@default_graph_id)

      expected_root_ids = BatchMatcher.match(generated.graph, generated.standing_query)

      actual_root_ids =
        standing_query_id
        |> then(&Manager.matched_node_ids(@default_graph_id, &1))
        |> MapSet.intersection(MapSet.new(Map.keys(generated.graph)))

      assert actual_root_ids == expected_root_ids

      # `on_exit` is final crash-safety cleanup for the test process.
      # These in-loop clears prevent stale standing-query registrations and
      # manager bookkeeping from accumulating across many generated cases in one
      # `check all`. Node processes still accumulate within one property run and
      # foreign matches from earlier cases are filtered out below by the
      # intersection with this case's graph; suite-level teardown happens in
      # setup/on_exit via `Testing.clear_live_nodes/0`.
      Registry.clear()
      Manager.clear(@default_graph_id)
    end
  end

  # Shuffles operations and appends a few random duplicates to exercise idempotence.
  #
  # Returns one flat list: `shuffled ++ duplicates`. The duplicates model a late
  # re-delivery baseline (same facts delivered again after the original shuffled
  # delivery), not interleaved duplicates.
  defp shuffled_with_duplicates(operations) do
    StreamData.bind(StreamData.shuffle(operations), fn shuffled_operations ->
      StreamData.bind(duplicate_operations(operations), fn duplicates ->
        # `constant/1` only lifts the already-built list into a generator; the
        # shuffle/duplicate choices happened in the surrounding binds.
        StreamData.constant(shuffled_operations ++ duplicates)
      end)
    end)
  end

  # Picks a small number of duplicate operations; empty when there is nothing to duplicate.
  #
  # Draws one list (0..min(n, 6)) of independently picked operations from the
  # original operations list, so repeats are possible within the duplicate list.
  defp duplicate_operations([]), do: StreamData.constant([])

  defp duplicate_operations(operations) do
    StreamData.list_of(StreamData.member_of(operations),
      min_length: 0,
      max_length: min(length(operations), 6)
    )
  end

  # Configurable run count so CI can stress more cases without slowing local loops.
  defp max_runs do
    "STREAMING_GRAPH_ORACLE_MAX_RUNS"
    |> System.get_env(Integer.to_string(@default_max_runs))
    |> String.to_integer()
  end
end
