defmodule StreamingGraph.Persistence.Store do
  @moduledoc """
  Behaviour and dispatch for one graph instance's durable store.

  The store persists node states, the applied write-batch journal, compiled
  standing-query plans, and graph-level meta across four adapter-neutral
  tables (docs/domains/persistence.md section 8). One store serves one graph
  instance and registers under `{graph_id, :persistence_store}` in
  `StreamingGraph.Graphs`.

  There is **no persistence GenServer on the write path** (section 2): a
  store's own process exists for lifecycle only — opening and closing its
  resource — while every data operation is a direct call on the resolved
  `Handle`, dispatched to the adapter with no process hop:

      handle = Store.fetch_store(graph_id)
      Store.put_node_state(handle, node_id, {last_seq, node_state})

  Adapters implement the callbacks below. `Store.Memory` ships as the v1 test
  adapter; `Store.RocksDB` follows in ticket sg-595.6. Every adapter stores
  envelope-wrapped, codec-encoded bytes — never raw Elixir terms — so tests
  catch data that would not survive a JSON round trip.

  Journal records (sections 3.4 and 8.2), keyed by `graph_seq`:

      {:batch, seq, node_id, write_ops, source, timestamp_ms}
      {:ingest_watermark, seq, stream_id, offset}

  Constraints inherited from the multi-node roadmap (section 10.3): no
  cross-node-id transactions, keys shard by node id, scans are best-effort,
  and `get_node_states/3` exists from day one for the cold read path.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeState
  alias StreamingGraph.Persistence.Store.Handle
  alias StreamingGraph.StandingQuery

  @adapter_key :adapter
  @default_adapter StreamingGraph.Persistence.Store.Memory

  @typedoc "The raw, adapter-defined store resource behind a `Handle`."
  @type store :: term()

  @typedoc "The resolved handle onto one open store."
  @type handle :: Handle.t()

  @typedoc "Per-graph journal sequence (section 3.4)."
  @type graph_seq :: pos_integer()

  @typedoc "Ingest stream identity and offset range (section 4.3)."
  @type stream_id :: String.t()
  @type offset_range :: integer() | {integer(), integer()}

  @typedoc "Millis-since-epoch stamp on a batch record."
  @type timestamp_ms :: integer()

  @typedoc "One applied write batch (section 8.2)."
  @type batch_record ::
          {:batch, graph_seq(), NodeState.node_id(), [term()], [{stream_id(), offset_range()}],
           timestamp_ms()}

  @typedoc "The coordinator's durable statement about one ingest stream."
  @type watermark_record :: {:ingest_watermark, graph_seq(), stream_id(), integer()}

  @typedoc "Anything journaled by the write path or a stream coordinator."
  @type journal_record :: batch_record() | watermark_record()

  @typedoc "A materialized node record: `{last_seq, node_state}` (section 8.1)."
  @type node_state_record :: {non_neg_integer(), NodeState.t()}

  @typedoc "One multi-get result, aligned with the requested ids."
  @type node_state_result :: {:ok, node_state_record()} | :not_found

  @typedoc "Where to resume reading one ingest stream (section 4.4)."
  @type watermark :: {graph_seq(), integer()}

  # -- lifecycle --------------------------------------------------------------

  @doc """
  Returns the child specification for one graph's store, from the configured
  adapter (option `:adapter`, default `Store.Memory`).
  """
  @spec child_spec(Graphs.graph_id(), keyword()) :: Supervisor.child_spec()
  def child_spec(graph_id, options \\ []) do
    {adapter, options} = Keyword.pop(options, @adapter_key, @default_adapter)
    adapter.child_spec(graph_id, options)
  end

  @doc """
  Resolves the store handle of `graph_id`, raising when no store is running.
  """
  @spec fetch_store(Graphs.graph_id()) :: handle()
  def fetch_store(graph_id) do
    Graphs.fetch_component(graph_id, :persistence_store)
  end

  # -- data dispatch (no process hop: direct adapter calls) -------------------

  @doc "Persists one node's materialized state record."
  @spec put_node_state(handle(), NodeState.node_id(), node_state_record()) :: :ok
  def put_node_state(%Handle{adapter: adapter, store: store}, node_id, record) do
    adapter.put_node_state(store, node_id, record)
  end

  @doc "Reads one node's materialized state record, or `:not_found`."
  @spec get_node_state(handle(), NodeState.node_id()) ::
          {:ok, node_state_record()} | :not_found
  def get_node_state(%Handle{adapter: adapter, store: store}, node_id) do
    adapter.get_node_state(store, node_id)
  end

  @doc "Reads many node records in input order, reporting each missing id."
  @spec get_node_states(handle(), [NodeState.node_id()]) :: [node_state_result()]
  def get_node_states(%Handle{adapter: adapter, store: store}, node_ids) do
    adapter.get_node_states(store, node_ids)
  end

  @doc "Deletes one node's materialized state record."
  @spec delete_node_state(handle(), NodeState.node_id()) :: :ok
  def delete_node_state(%Handle{adapter: adapter, store: store}, node_id) do
    adapter.delete_node_state(store, node_id)
  end

  @doc "Appends one journal record, durable when this returns."
  @spec append_journal(handle(), journal_record()) :: :ok
  def append_journal(%Handle{adapter: adapter, store: store}, record) do
    adapter.append_journal(store, record)
  end

  @doc """
  Reads the journal tail: records for `node_id` (or every node with `:all`)
  with a sequence greater than `after_seq`, in sequence order.
  """
  @spec journal_tail(handle(), NodeState.node_id() | :all, graph_seq()) :: [journal_record()]
  def journal_tail(%Handle{adapter: adapter, store: store}, node_id, after_seq) do
    adapter.journal_tail(store, node_id, after_seq)
  end

  @doc "Reads the latest journaled ingest watermark marker for `stream_id`."
  @spec latest_ingest_watermark(handle(), stream_id()) :: {:ok, watermark()} | :none
  def latest_ingest_watermark(%Handle{adapter: adapter, store: store}, stream_id) do
    adapter.latest_ingest_watermark(store, stream_id)
  end

  @doc "Reads the highest journaled sequence, or 0 on an empty journal."
  @spec highest_seq(handle()) :: non_neg_integer()
  def highest_seq(%Handle{adapter: adapter, store: store}) do
    adapter.highest_seq(store)
  end

  @doc "Persists one compiled standing query for boot reload."
  @spec put_standing_query(handle(), StandingQuery.standing_query_id(), StandingQuery.t()) ::
          :ok
  def put_standing_query(%Handle{adapter: adapter, store: store}, standing_query_id, plan) do
    adapter.put_standing_query(store, standing_query_id, plan)
  end

  @doc "Reads one compiled standing query, or `:not_found`."
  @spec get_standing_query(handle(), StandingQuery.standing_query_id()) ::
          {:ok, StandingQuery.t()} | :not_found
  def get_standing_query(%Handle{adapter: adapter, store: store}, standing_query_id) do
    adapter.get_standing_query(store, standing_query_id)
  end

  @doc "Lists every persisted standing query with its id."
  @spec list_standing_queries(handle()) :: [
          {StandingQuery.standing_query_id(), StandingQuery.t()}
        ]
  def list_standing_queries(%Handle{adapter: adapter, store: store}) do
    adapter.list_standing_queries(store)
  end

  @doc "Deletes one persisted standing query."
  @spec delete_standing_query(handle(), StandingQuery.standing_query_id()) :: :ok
  def delete_standing_query(%Handle{adapter: adapter, store: store}, standing_query_id) do
    adapter.delete_standing_query(store, standing_query_id)
  end

  @doc """
  Enumerates every persisted node id, best-effort per adapter (section 10.3).
  Never creates nodes for the ids it yields.
  """
  @spec scan_node_ids(handle()) :: Enumerable.t()
  def scan_node_ids(%Handle{adapter: adapter, store: store}) do
    adapter.scan_node_ids(store)
  end

  @doc "Drops journal records strictly before `before_seq` (section 8.2)."
  @spec prune_journal(handle(), graph_seq()) :: :ok
  def prune_journal(%Handle{adapter: adapter, store: store}, before_seq) do
    adapter.prune_journal(store, before_seq)
  end

  @doc "Releases the store's resource; lifecycle remains with supervision."
  @spec stop(handle()) :: :ok
  def stop(%Handle{adapter: adapter, store: store}) do
    adapter.stop(store)
  end

  # -- behaviour --------------------------------------------------------------

  @callback child_spec(Graphs.graph_id(), keyword()) :: Supervisor.child_spec()
  @callback stop(store()) :: :ok

  @callback put_node_state(store(), NodeState.node_id(), node_state_record()) :: :ok
  @callback get_node_state(store(), NodeState.node_id()) ::
              {:ok, node_state_record()} | :not_found
  @callback get_node_states(store(), [NodeState.node_id()]) :: [node_state_result()]
  @callback delete_node_state(store(), NodeState.node_id()) :: :ok

  @callback append_journal(store(), journal_record()) :: :ok
  @callback journal_tail(store(), NodeState.node_id() | :all, graph_seq()) :: [journal_record()]
  @callback latest_ingest_watermark(store(), stream_id()) :: {:ok, watermark()} | :none
  @callback highest_seq(store()) :: non_neg_integer()

  @callback put_standing_query(store(), StandingQuery.standing_query_id(), StandingQuery.t()) ::
              :ok
  @callback get_standing_query(store(), StandingQuery.standing_query_id()) ::
              {:ok, StandingQuery.t()} | :not_found
  @callback list_standing_queries(store()) :: [
              {StandingQuery.standing_query_id(), StandingQuery.t()}
            ]
  @callback delete_standing_query(store(), StandingQuery.standing_query_id()) :: :ok

  @callback scan_node_ids(store()) :: Enumerable.t()
  @callback prune_journal(store(), graph_seq()) :: :ok
end
