defmodule StreamingGraph.Persistence.Store.Memory do
  @moduledoc """
  ETS-backed `StreamingGraph.Persistence.Store` adapter for tests.

  It implements the full store contract — including the journal, ingest
  watermarks, and retention — over one unnamed `:ordered_set` ETS table, and
  stores envelope-wrapped, codec-encoded bytes exactly like `Store.RocksDB`
  will: a table of live terms would let tests pass on data that would not
  survive a JSON round trip (docs/domains/persistence.md section 10.2).

  Table layout: one row per stored record, keyed by

      {:node_state, node_id}         -> encoded `{last_seq, node_state}` bytes
      {:journal, graph_seq}          -> encoded journal record bytes
      {:standing_query, id}          -> encoded compiled plan bytes
      {:meta, key}                   -> encoded scalar bytes
      {:watermark_index, stream_id}  -> {graph_seq, offset} (latest marker hint)

  The `:ordered_set` ordering makes journal reads cheap: every
  `{:journal, seq}` key sorts contiguously in sequence order, so the tail and
  the highest sequence are key walks, not table scans.

  Lifecycle (section 10.1.1): the GenServer exists only to own the table and
  register the handle in `StreamingGraph.Graphs`; it is never messaged for
  data. Started under a graph, the table dies with the graph. Started
  standalone by a test supervisor, the store outlives any graph it served —
  that is the kill-the-graph-and-restore-from-the-surviving-store topology.
  When a live registration already exists for the graph id, `init/1` returns
  `:ignore` and the graph reuses the running store.
  """

  @behaviour StreamingGraph.Persistence.Store

  use GenServer

  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeState
  alias StreamingGraph.Persistence.Codec.JSON
  alias StreamingGraph.Persistence.Store

  @typep handle :: Store.store()

  @seq_high_water_key "seq_high_water"
  @registration_retries 10
  @registration_retry_interval 5

  # -- lifecycle --------------------------------------------------------------

  # Unnamed on purpose (like `StandingQuery.Registry`): the process is never
  # messaged for data, and its handle is registered in `StreamingGraph.Graphs`
  # from `init/1` so callers resolve the table ref, not the pid.
  @doc "Starts the memory store of the addressed graph."
  @spec start_link(Graphs.graph_id(), keyword()) :: GenServer.on_start()
  def start_link(graph_id, options \\ []) when is_binary(graph_id) do
    GenServer.start_link(__MODULE__, {graph_id, options})
  end

  @impl Store
  @doc "Returns the child specification for one graph's memory store."
  @spec child_spec(Graphs.graph_id(), keyword()) :: Supervisor.child_spec()
  def child_spec(graph_id, options \\ []) do
    %{
      id: {__MODULE__, graph_id},
      start: {__MODULE__, :start_link, [graph_id, options]},
      restart: :permanent,
      type: :worker
    }
  end

  @impl GenServer
  def init({graph_id, _options}) do
    case running_registration(graph_id) do
      {:ok, _live_handle} ->
        :ignore

      :error ->
        open_and_register(graph_id)
    end
  end

  # A live registration means another store process already serves this graph:
  # reuse it instead of shadowing its table. A stale registration (its owner
  # died and the registry has not cleaned up yet) is re-registered over.
  @spec running_registration(Graphs.graph_id()) :: {:ok, term()} | :error
  defp running_registration(graph_id) do
    case Graphs.component(graph_id, :persistence_store) do
      {:ok, handle} ->
        if live_table?(handle), do: {:ok, handle}, else: :error

      :error ->
        :error
    end
  end

  @spec live_table?(term()) :: boolean()
  defp live_table?(%StreamingGraph.Persistence.Store.Handle{store: table}) do
    :ets.info(table) != :undefined
  end

  defp live_table?(_other), do: false

  @spec open_and_register(Graphs.graph_id()) :: {:ok, handle()}
  defp open_and_register(graph_id) do
    table =
      :ets.new(:streaming_graph_persistence_store_memory, [
        :set,
        :ordered_set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])

    :ok = seed_meta(table)

    register_with_retries(graph_id, table, @registration_retries)
  end

  # Registers through the Registry directly: a stale registration whose owner
  # died moments before is tolerated with bounded retries, and a live
  # registration (another store already serving this graph) makes the
  # redundant store return `:ignore`.
  @spec register_with_retries(Graphs.graph_id(), handle(), non_neg_integer()) ::
          {:ok, handle()}
  defp register_with_retries(graph_id, table, retries_left) do
    case Registry.register(Graphs, {graph_id, :persistence_store}, store_handle(table)) do
      {:ok, _owner_pid} ->
        {:ok, table}

      {:error, {:already_registered, _owner_pid}} when retries_left > 0 ->
        case running_registration(graph_id) do
          {:ok, _live_handle} ->
            :ets.delete(table)
            :ignore

          :error ->
            Process.sleep(@registration_retry_interval)
            register_with_retries(graph_id, table, retries_left - 1)
        end

      {:error, {:already_registered, _owner_pid}} ->
        :ets.delete(table)

        raise RuntimeError,
              "could not register the memory store of graph #{inspect(graph_id)} in " <>
                "StreamingGraph.Graphs: a stale registration was never cleaned up"
    end
  end

  @spec store_handle(handle()) :: StreamingGraph.Persistence.Store.Handle.t()
  defp store_handle(table) do
    %StreamingGraph.Persistence.Store.Handle{adapter: __MODULE__, store: table}
  end

  # The store must run before any node process starts; its ETS table dies with
  # this process, so `terminate/2` has nothing to release.
  @impl GenServer
  def terminate(_reason, _table), do: :ok

  # -- data contract (direct ETS calls, no process hop) -----------------------

  @impl Store
  @doc false
  def stop(_table), do: :ok

  @impl Store
  @doc false
  def put_node_state(table, node_id, {last_seq, node_state}) do
    {:ok, bytes} = JSON.encode(:node_state, {last_seq, node_state})
    put_bytes(table, {:node_state, node_id}, bytes)
  end

  @impl Store
  @doc false
  def get_node_state(table, node_id) do
    case :ets.lookup(table, {:node_state, node_id}) do
      [{_key, bytes}] -> decode_record(:node_state, bytes)
      [] -> :not_found
    end
  end

  @impl Store
  @doc false
  def get_node_states(table, node_ids) do
    Enum.map(node_ids, &get_node_state(table, &1))
  end

  @impl Store
  @doc false
  def delete_node_state(table, node_id), do: delete_key(table, {:node_state, node_id})

  @impl Store
  @doc false
  def append_journal(table, record) do
    seq = journal_seq(record)
    {:ok, bytes} = JSON.encode(:journal_record, record)
    put_bytes(table, {:journal, seq}, bytes)
    update_watermark_index(table, record, seq)
    record_high_water(table, seq)
  end

  @impl Store
  @doc false
  def journal_tail(table, node_id, after_seq) do
    table
    |> journal_rows(after_seq)
    |> decode_records()
    |> filter_tail(node_id)
  end

  @impl Store
  @doc false
  def latest_ingest_watermark(table, stream_id) do
    case :ets.lookup(table, {:watermark_index, stream_id}) do
      [{_key, watermark}] -> {:ok, watermark}
      [] -> :none
    end
  end

  @impl Store
  @doc false
  def highest_seq(table) do
    case :ets.lookup(table, {:meta, @seq_high_water_key}) do
      [{_key, bytes}] ->
        {:ok, %{@seq_high_water_key => seq}} = decode_record(:meta, bytes)
        seq

      [] ->
        0
    end
  end

  @impl Store
  @doc false
  def put_standing_query(table, standing_query_id, plan) do
    {:ok, bytes} = JSON.encode(:standing_query, plan)
    put_bytes(table, {:standing_query, standing_query_id}, bytes)
  end

  @impl Store
  @doc false
  def get_standing_query(table, standing_query_id) do
    case :ets.lookup(table, {:standing_query, standing_query_id}) do
      [{_key, bytes}] -> decode_record(:standing_query, bytes)
      [] -> :not_found
    end
  end

  @impl Store
  @doc false
  def list_standing_queries(table) do
    match_spec = [{{{:standing_query, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}]

    for {standing_query_id, bytes} <- :ets.select(table, match_spec),
        {:ok, plan} <- [decode_record(:standing_query, bytes)] do
      {standing_query_id, plan}
    end
  end

  @impl Store
  @doc false
  def delete_standing_query(table, standing_query_id) do
    delete_key(table, {:standing_query, standing_query_id})
  end

  @impl Store
  @doc false
  def scan_node_ids(table) do
    Stream.resource(
      fn -> :ets.match(table, {{:node_state, :"$1"}, :_}, 500) end,
      fn
        {matches, continuation} -> {matches, :ets.match(continuation)}
        :"$end_of_table" -> {:halt, nil}
      end,
      fn _continuation -> :ok end
    )
    |> Stream.flat_map(& &1)
  end

  @impl Store
  @doc false
  def prune_journal(table, before_seq) do
    match_spec = [{{{:journal, :"$1"}, :_}, [{:<, :"$1", before_seq}], [true]}]
    :ets.select_delete(table, match_spec)
    :ok
  end

  # -- internals --------------------------------------------------------------

  @spec journal_seq(Store.journal_record()) :: Store.graph_seq()
  defp journal_seq({:batch, seq, _node_id, _ops, _source, _timestamp}), do: seq
  defp journal_seq({:ingest_watermark, seq, _stream_id, _offset}), do: seq

  @spec put_bytes(handle(), term(), binary()) :: :ok
  defp put_bytes(table, key, bytes) do
    true = :ets.insert(table, {key, bytes})
    :ok
  end

  @spec decode_record(JSON.payload_kind(), binary()) ::
          {:ok, term()} | :not_found
  defp decode_record(kind, bytes) do
    case JSON.decode(kind, bytes) do
      {:ok, value} -> {:ok, value}
      # Stored bytes are always our own envelope+codec output; a decode
      # failure means a corrupted table, reported as a miss for the caller.
      {:error, _reason} -> :not_found
    end
  end

  @spec delete_key(handle(), term()) :: :ok
  defp delete_key(table, key) do
    true = :ets.delete(table, key)
    :ok
  end

  @spec seed_meta(handle()) :: :ok
  defp seed_meta(table) do
    {:ok, bytes} = JSON.encode(:meta, %{@seq_high_water_key => 0})
    true = :ets.insert(table, {{:meta, @seq_high_water_key}, bytes})
    :ok
  end

  @spec record_high_water(handle(), Store.graph_seq()) :: :ok
  defp record_high_water(table, seq) do
    if seq > highest_seq(table) do
      {:ok, bytes} = JSON.encode(:meta, %{@seq_high_water_key => seq})
      true = :ets.insert(table, {{:meta, @seq_high_water_key}, bytes})
    end

    :ok
  end

  @spec update_watermark_index(handle(), Store.journal_record(), Store.graph_seq()) :: :ok
  defp update_watermark_index(table, {:ingest_watermark, seq, stream_id, offset}, seq) do
    true = :ets.insert(table, {{:watermark_index, stream_id}, {seq, offset}})
    :ok
  end

  defp update_watermark_index(_table, _batch_record, _seq), do: :ok

  # Journal keys are contiguous in sequence order under :ordered_set; this
  # walks forward from `after_seq` until the journal partition ends.
  @spec journal_rows(handle(), Store.graph_seq()) :: [{Store.graph_seq(), binary()}]
  defp journal_rows(table, after_seq) do
    collect_journal_rows(table, :ets.next(table, {:journal, after_seq}), [])
  end

  @spec collect_journal_rows(handle(), term(), [{Store.graph_seq(), binary()}]) ::
          [{Store.graph_seq(), binary()}]
  defp collect_journal_rows(_table, :"$end_of_table", rows), do: Enum.reverse(rows)

  defp collect_journal_rows(table, {:journal, seq} = key, rows) do
    [{^key, bytes}] = :ets.lookup(table, key)
    collect_journal_rows(table, :ets.next(table, key), [{seq, bytes} | rows])
  end

  defp collect_journal_rows(_table, _beyond_journal, rows), do: Enum.reverse(rows)

  @spec decode_records([{Store.graph_seq(), binary()}]) :: [Store.journal_record()]
  defp decode_records(rows) do
    for {seq, bytes} <- rows, {:ok, record} <- [decode_record(:journal_record, bytes)] do
      ^seq = journal_seq(record)
      record
    end
  end

  @spec filter_tail([Store.journal_record()], NodeState.node_id() | :all) ::
          [Store.journal_record()]
  defp filter_tail(records, :all), do: records

  defp filter_tail(records, node_id) do
    for record <- records, batch_node_id(record) == node_id, do: record
  end

  @spec batch_node_id(Store.journal_record()) :: NodeState.node_id() | nil
  defp batch_node_id({:batch, _seq, node_id, _ops, _source, _timestamp}), do: node_id
  defp batch_node_id({:ingest_watermark, _seq, _stream_id, _offset}), do: nil
end
