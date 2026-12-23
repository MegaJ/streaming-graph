defmodule StreamingGraph.StandingQuery.Registry do
  @moduledoc """
  ETS-backed registry of one graph's compiled standing queries.

  One unnamed `:public` table per graph, owned by the graph's registry process.
  Nodes read the table to learn which standing queries exist; the graph's
  StandingQueryManager owns writes and nodes treat the table as read-only. The
  table ref is resolved through the graph's `StreamingGraph.Graph.Context` on
  each use and dies with the graph.

  Phase 1 deliberately has no `:heir`/`:ets.give_away/3` hand-back (that is the
  deferred second phase, sg-vuu.6): if the owning registry process crashes, its
  unnamed ETS table and any stored queries die with it. The supervised restart
  creates a fresh empty table in `init/1` and re-registers it in
  `StreamingGraph.Graphs`, so every later context resolution adopts the new
  table; a match notification for a query lost this way is logged and ignored.
  Other graphs are never affected: each call resolves its own graph's table,
  so a crash-restart of one graph's registry leaves every other graph's table
  untouched.

  The zero-arity and single-binary functions are transitional shims that
  operate on the default graph (`StreamingGraph.default_graph_id/0`); they
  keep the current suite green until suites move to private instances.
  """

  use GenServer

  alias StreamingGraph.Graphs
  alias StreamingGraph.StandingQuery

  @spec start_link(Graphs.graph_id(), keyword()) :: GenServer.on_start()
  def start_link(graph_id, options \\ []) do
    GenServer.start_link(__MODULE__, graph_id, options)
  end

  @impl GenServer
  def init(graph_id) do
    # Unnamed table on purpose: the ref is registered in `StreamingGraph.Graphs`
    # and resolved through the graph context, not addressed by a global name.
    table =
      :ets.new(:streaming_graph_standing_query_registry, [
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])

    :ok = Graphs.register_component(graph_id, :standing_query_registry, table)
    {:ok, table}
  end

  @doc """
  Returns the ETS table of the addressed graph, raising when the graph is not
  running.
  """
  @spec table(Graphs.graph_id()) :: :ets.tid()
  def table(graph_id), do: Graphs.fetch_context(graph_id).standing_query_table

  @doc "Stores one compiled standing query in the addressed graph's registry."
  @spec put(Graphs.graph_id(), StandingQuery.t()) :: :ok
  def put(graph_id, %StandingQuery{standing_query_id: standing_query_id} = standing_query)
      when is_binary(standing_query_id) do
    true = :ets.insert(table(graph_id), {standing_query_id, standing_query})
    :ok
  end

  @doc "Returns the standing query registered under `standing_query_id` in the addressed graph."
  @spec get(Graphs.graph_id(), StandingQuery.standing_query_id()) ::
          {:ok, StandingQuery.t()} | :error
  def get(graph_id, standing_query_id) when is_binary(standing_query_id) do
    case :ets.lookup(table(graph_id), standing_query_id) do
      [{^standing_query_id, standing_query}] -> {:ok, standing_query}
      [] -> :error
    end
  end

  @doc "Returns every standing query registered in the addressed graph, sorted by id."
  @spec all(Graphs.graph_id()) :: [StandingQuery.t()]
  def all(graph_id) do
    graph_id
    |> table()
    |> :ets.tab2list()
    |> Enum.map(fn {_standing_query_id, standing_query} -> standing_query end)
    |> Enum.sort_by(& &1.standing_query_id)
  end

  @doc "Clears the addressed graph's registered standing queries. Intended for tests."
  @spec clear(Graphs.graph_id()) :: :ok
  def clear(graph_id) do
    true = :ets.delete_all_objects(table(graph_id))
    :ok
  end

  @doc "Transitional shim: stores the query in the default graph's registry."
  @spec put(StandingQuery.t()) :: :ok
  def put(%StandingQuery{} = standing_query) do
    put(StreamingGraph.default_graph_id(), standing_query)
  end

  @doc "Transitional shim: reads the query from the default graph's registry."
  @spec get(StandingQuery.standing_query_id()) :: {:ok, StandingQuery.t()} | :error
  def get(standing_query_id) when is_binary(standing_query_id) do
    get(StreamingGraph.default_graph_id(), standing_query_id)
  end

  @doc "Transitional shim: lists the default graph's registered standing queries."
  @spec all() :: [StandingQuery.t()]
  def all, do: all(StreamingGraph.default_graph_id())

  @doc "Transitional shim: clears the default graph's registered standing queries."
  @spec clear() :: :ok
  def clear, do: clear(StreamingGraph.default_graph_id())
end
