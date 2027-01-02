defmodule StreamingGraph.Testing.PersistenceStoreContract do
  @moduledoc """
  The shared Store contract suite every persistence adapter must satisfy.

  Adapter test files run it with:

      use StreamingGraph.Testing.PersistenceStoreContract, adapter: SomeAdapter

  The suite starts one store of the adapter per test (under the test
  supervisor, per docs/domains/persistence.md section 10.1.1 "tests own their
  topology"), resolves its handle through `StreamingGraph.Graphs`, and
  exercises the full data contract: node states, the journal, ingest
  watermark reads, standing-query plans, scans, and journal retention.
  """

  use ExUnit.CaseTemplate

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeState

  using(options) do
    adapter = Keyword.fetch!(options, :adapter)

    quote do
      use ExUnit.Case, async: true

      import StreamingGraph.Testing.PersistenceStoreContract,
        only: [build_node_state: 1, build_standing_query: 1, same_plan?: 2]

      alias StreamingGraph.Graphs
      alias StreamingGraph.NodeId
      alias StreamingGraph.NodeState
      alias StreamingGraph.Persistence.Store
      alias unquote(adapter), as: Adapter

      @adapter unquote(adapter)

      setup do
        graph_id = "store-contract-#{System.unique_integer([:positive])}"

        start_supervised!(Store.child_spec(graph_id, adapter: Adapter))
        handle = Store.fetch_store(graph_id)

        {:ok, graph_id: graph_id, handle: handle}
      end

      # -- node_state ---------------------------------------------------------

      test "put/get returns the same node state record", %{handle: handle} do
        node_id = NodeId.from_values(["contract", "node"])
        record = {3, build_node_state(node_id)}

        :ok = Store.put_node_state(handle, node_id, record)
        assert {:ok, ^record} = Store.get_node_state(handle, node_id)
      end

      test "a never-written node id is not found", %{handle: handle} do
        node_id = NodeId.from_values(["contract", "missing"])
        assert Store.get_node_state(handle, node_id) == :not_found
      end

      test "get_node_states preserves input order and reports missing ids", %{handle: handle} do
        first = NodeId.from_values(["contract", "first"])
        second = NodeId.from_values(["contract", "second"])
        missing = NodeId.from_values(["contract", "missing"])

        :ok = Store.put_node_state(handle, first, {1, build_node_state(first)})
        :ok = Store.put_node_state(handle, second, {2, build_node_state(second)})

        assert [
                 {:ok, {1, _first_state}},
                 :not_found,
                 {:ok, {2, _second_state}}
               ] = Store.get_node_states(handle, [first, missing, second])
      end

      test "delete_node_state makes the record not found", %{handle: handle} do
        node_id = NodeId.from_values(["contract", "gone"])

        :ok = Store.put_node_state(handle, node_id, {1, build_node_state(node_id)})
        :ok = Store.delete_node_state(handle, node_id)

        assert Store.get_node_state(handle, node_id) == :not_found
      end

      test "a later write replaces the earlier record", %{handle: handle} do
        node_id = NodeId.from_values(["contract", "updated"])

        :ok = Store.put_node_state(handle, node_id, {1, build_node_state(node_id)})
        :ok = Store.put_node_state(handle, node_id, {9, build_node_state(node_id)})

        assert {:ok, {9, _}} = Store.get_node_state(handle, node_id)
      end

      # -- journal --------------------------------------------------------------

      test "append_journal and journal_tail return records in seq order", %{handle: handle} do
        one = NodeId.from_values(["contract", "one"])
        two = NodeId.from_values(["contract", "two"])

        batch = fn seq, node_id ->
          {:batch, seq, node_id, [{:add_label, "Contract"}], [], 1_700_000_000_000 + seq}
        end

        :ok = Store.append_journal(handle, batch.(2, two))
        :ok = Store.append_journal(handle, batch.(1, one))
        :ok = Store.append_journal(handle, batch.(4, one))

        assert [
                 {:batch, 1, ^one, _, _, _},
                 {:batch, 2, ^two, _, _, _},
                 {:batch, 4, ^one, _, _, _}
               ] = Store.journal_tail(handle, :all, 0)
      end

      test "journal_tail scopes by node id and after_seq", %{handle: handle} do
        one = NodeId.from_values(["contract", "one"])
        two = NodeId.from_values(["contract", "two"])

        batch = fn seq, node_id ->
          {:batch, seq, node_id, [], [], 1_700_000_000_000}
        end

        for {seq, node_id} <- [{1, one}, {2, two}, {3, one}, {4, two}] do
          :ok = Store.append_journal(handle, batch.(seq, node_id))
        end

        assert [{:batch, 1, ^one, _, _, _}, {:batch, 3, ^one, _, _, _}] =
                 Store.journal_tail(handle, one, 0)

        assert [{:batch, 3, ^one, _, _, _}] = Store.journal_tail(handle, one, 1)
        assert [] = Store.journal_tail(handle, one, 3)
      end

      test "highest_seq tracks the largest journaled sequence", %{handle: handle} do
        one = NodeId.from_values(["contract", "one"])
        batch = {:batch, 5, one, [], [], 1_700_000_000_000}

        assert Store.highest_seq(handle) == 0
        :ok = Store.append_journal(handle, batch)
        assert Store.highest_seq(handle) == 5
      end

      test "the ingest watermark marker is journaled and readable per stream", %{handle: handle} do
        :ok =
          Store.append_journal(handle, {:ingest_watermark, 7, "stream-a", 100})

        :ok =
          Store.append_journal(handle, {:ingest_watermark, 9, "stream-b", 50})

        :ok =
          Store.append_journal(handle, {:ingest_watermark, 12, "stream-a", 200})

        assert Store.latest_ingest_watermark(handle, "stream-a") == {:ok, {12, 200}}
        assert Store.latest_ingest_watermark(handle, "stream-b") == {:ok, {9, 50}}
        assert Store.latest_ingest_watermark(handle, "stream-c") == :none

        assert [
                 {:ingest_watermark, 7, "stream-a", 100},
                 {:ingest_watermark, 9, "stream-b", 50},
                 {:ingest_watermark, 12, "stream-a", 200}
               ] = Store.journal_tail(handle, :all, 0)
      end

      test "a tail after the highest sequence is empty", %{handle: handle} do
        one = NodeId.from_values(["contract", "tail-end"])
        :ok = Store.append_journal(handle, {:batch, 5, one, [], [], 1_700_000_000_000})

        # One past the highest journaled sequence: no journal keys remain.
        assert [] = Store.journal_tail(handle, :all, 6)
      end

      test "prune_journal drops records strictly before the floor", %{handle: handle} do
        one = NodeId.from_values(["contract", "one"])

        batch = {:batch, 3, one, [], [], 1_700_000_000_000}

        :ok = Store.append_journal(handle, {:batch, 1, one, [], [], 1_700_000_000_000})
        :ok = Store.append_journal(handle, batch)
        :ok = Store.append_journal(handle, {:ingest_watermark, 2, "stream-a", 10})

        :ok = Store.prune_journal(handle, 3)

        assert [{:batch, 3, ^one, _, _, _}] = Store.journal_tail(handle, :all, 0)
        assert Store.latest_ingest_watermark(handle, "stream-a") == {:ok, {2, 10}}
        assert Store.highest_seq(handle) == 3
      end

      # -- standing queries -----------------------------------------------------

      test "standing query plans persist and list", %{handle: handle} do
        query = build_standing_query("alpha")
        other = build_standing_query("beta")

        :ok = Store.put_standing_query(handle, query.standing_query_id, query)
        :ok = Store.put_standing_query(handle, other.standing_query_id, other)

        assert {:ok, reloaded} =
                 Store.get_standing_query(handle, query.standing_query_id)

        assert same_plan?(reloaded, query)

        listed = Store.list_standing_queries(handle) |> Map.new()

        assert map_size(listed) == 2
        assert same_plan?(listed[query.standing_query_id], query)
        assert same_plan?(listed[other.standing_query_id], other)

        :ok = Store.delete_standing_query(handle, query.standing_query_id)
        assert Store.get_standing_query(handle, query.standing_query_id) == :not_found
        assert [_only_remaining] = Store.list_standing_queries(handle)
      end

      test "an unregistered standing query id is not found", %{handle: handle} do
        assert Store.get_standing_query(handle, "never-registered") == :not_found
      end

      # -- scans ----------------------------------------------------------------

      test "scan_node_ids enumerates every written node id without creating nodes", %{
        handle: handle
      } do
        written = for name <- ["a", "b", "c"], do: NodeId.from_values(["contract", name])

        for {node_id, seq} <- Enum.zip(written, Stream.iterate(1, &(&1 + 1))) do
          :ok = Store.put_node_state(handle, node_id, {seq, build_node_state(node_id)})
        end

        scanned = Store.scan_node_ids(handle) |> Enum.sort()

        assert scanned == Enum.sort(written)
      end

      test "stop/1 is a no-op on an open handle", %{handle: handle} do
        assert Store.stop(handle) == :ok
      end
    end
  end

  @doc false
  def build_node_state(node_id) do
    %NodeState{
      node_id: node_id,
      properties: %{"contract" => "store"},
      labels: MapSet.new(["Stored"]),
      half_edges:
        MapSet.new([
          {:outgoing, "CONTRACTS", NodeId.from_values(["contract", "other"])}
        ]),
      standing_query_states: %{}
    }
  end

  @doc false
  def build_standing_query(case_prefix) do
    pattern = %{
      name: "root",
      local_predicates: [{:property_equals, "type", "WRITE"}],
      children: []
    }

    StreamingGraph.Testing.StandingQueryPatternGenerators.build_standing_query(
      case_prefix,
      pattern
    )
  end

  @doc false
  # A recompiled regex is never `==` to the original compiled term, so plans
  # are compared modulo their regexes' source and options.
  def same_plan?(reloaded, original) do
    normalized =
      fn query ->
        %{
          query
          | subpatterns:
              Map.new(query.subpatterns, fn {subpattern_id, subpattern} ->
                {subpattern_id,
                 %{
                   subpattern
                   | local_predicates:
                       Enum.map(subpattern.local_predicates, fn
                         {:property_matches_regex, key, regex} ->
                           {:property_matches_regex, key,
                            {Regex.source(regex), Regex.opts(regex)}}

                         predicate ->
                           predicate
                       end)
                 }}
              end)
        }
      end

    normalized.(reloaded) == normalized.(original)
  end
end
